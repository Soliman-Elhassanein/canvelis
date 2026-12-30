import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/embeds/pdf_windows.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults, DeviceSettings, PdfTool;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/web_pages.dart' show webPicture, webPicturePng;

final _ring = find.byKey(const ValueKey('pinned-ring'));

core.EmbedFrame _card(int id, {double uiScale = 1}) => core
    .frame(width: desktop.width / uiScale, height: desktop.height / uiScale, frameIntervalUs: BigInt.zero)
    .pinned.firstWhere((embed) => embed.id == id);

Future<int> _pinned(WidgetTester tester, {String link = 'outline.pdf', List<(int, int)> pages = const [(2, 5)],
    double uiScale = 1, VoidCallback? onBack, PdfTool? pdfTool}) async {
  final id = add(link: link, pages: pages);
  expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
  await open(tester, uiScale: uiScale, onBack: onBack, pdfTool: pdfTool);
  return id;
}


Future<void> _pageInMenu(WidgetTester tester, int id, String page) async {
  await openSettings(tester, id);
  expect(find.descendant(of: find.byKey(const ValueKey('pdf-page')), matching: find.text(page)), findsOneWidget);
  await tester.tap(find.descendant(of: pillOf(id), matching: find.byIcon(Icons.more_horiz)));
  await settlePill(tester);
  expect(find.byKey(const ValueKey('pdf-page')), findsNothing);
  expect(gripOf(id), findsOneWidget);
}

Future<Uint8List> _pixels(WidgetTester tester, Rect part) async => (await tester.runAsync(() async {
  final image = await captureImage(tester.element(find.byType(MaterialApp)));
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawImageRect(image, part, Offset.zero & part.size, Paint());
  final cut = await recorder.endRecording().toImage(part.width.round(), part.height.round());
  return (await cut.toByteData())!.buffer.asUint8List();
}))!;

double _difference(Uint8List a, Uint8List b) {
  var sum = 0;
  for (var i = 0; i < a.length; i++) {
    sum += (a[i] - b[i]).abs();
  }
  return sum / a.length;
}

void main() {
  setUpPdfWindows();

  PdfWindows pdfs(WidgetTester tester) => tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;

  testWidgets('pinned PDF ignores pen side buttons before taking focus', (tester) async {
    final id = await _pinned(tester, pdfTool: PdfTool.pen);
    final at = tester.getCenter(find.byType(PdfPagesView));
    expect(pdfs(tester).focused, isNull);
    for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
      for (final side in [kPrimaryStylusButton, kSecondaryStylusButton]) {
        for (final buttons in [side, side | kStylusContact]) {
          final pen = await tester.startGesture(at, kind: kind, buttons: buttons);
          expect(pdfs(tester).focused, isNull);
          await pen.cancel();
        }
      }
    }
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    expect(pdfs(tester).focused, id);
    await pen.cancel();
    await close(tester);
  });

  for (final pinned in [true, false]) {
    testWidgets('the list leaves zoomed pages in place with pinned=$pinned', (tester) async {
      final id = add();
      if (pinned) expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
      expect(core.setPdfView(id: id, page: 3, down: .5, across: .2, zoom: 2), isTrue);
      await open(tester);
      expect(find.byType(PdfPagesView), findsOneWidget);
      expect(pdfs(tester).readingOf(id)!.focus.hasFocus, isFalse);
      final pages = find.byType(PdfPagesView);
      final scroll = tester.widget<PdfPagesView>(pages).reading.scroll!;
      final before = (tester.getRect(pages), scroll.place, scroll.spot(1));
      expect(scroll.zoom, 2);
      for (final action in ['Contents and marks', 'Hide contents and marks']) {
        await openPill(tester, id);
        await tester.tap(find.byTooltip(action));
        await wait(tester, 4);
        expect(find.byType(PdfPanel), action.startsWith('Hide') ? findsNothing : findsOneWidget);
        expect((tester.getRect(pages), scroll.place, scroll.spot(1)), before);
      }
      await close(tester);
    });
  }

  testWidgets('expanded PDF controls follow the bar at each zoom', (tester) async {
    final id = add(pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    core.keepPdfMarksInCanvas(id: id, stay: true);
    RustEngine().changePdfMarks(id, remove: [], add: [
      for (final x in [.25, .28])
        AddPdfMark(1, PdfTextMark(id: '$x', color: 0xffffd63c, kind: PdfTextMarkKind.highlight,
            lines: [(left: x, top: .15, right: x + .025, bottom: .18)], comment: 'Note $x')),
    ]);
    await open(tester);
    final title = faceOf(id);
    final panel = find.byType(PdfPanel);
    double scale(Finder finder) => tester.getRect(finder).height / tester.getSize(finder).height;
    Future<void> zoom(double factor) async {
      core.zoomAt(x: 500, y: 0, factor: factor);
      coreChanged(tester);
      await wait(tester, 5);
    }
    for (final factor in [1.0, 0.5, 0.5]) {
      await zoom(factor);
      await openPill(tester, id);
      expect(tester.getRect(title).height, closeTo(38, .01));
    }
    await zoom(4);
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    await wheel(tester, const Offset(500, 400), 600);
    for (final factor in [1.0, 0.5, 0.5]) {
      await zoom(factor);
      await openPill(tester, id);
      final bar = tester.getRect(title);
      const ratio = 1.0;
      expect(bar.height, closeTo(38, .01));
      final icon = find.byKey(const ValueKey('pdf-comment-icon')).first;
      expect(tester.getRect(icon).width, closeTo(_card(id).pictureRect.width * 688 / 540 * .015, .01));
      await tester.tap(gripOf(id));
      await settlePill(tester);
      await tester.tapAt(tester.getCenter(icon));
      await wait(tester, 3);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('pdf-comment'))).controller!.text, 'Note 0.25');
      await tester.tap(find.byTooltip('Close note'));
      await settlePill(tester);
      await revealControl(tester, find.byTooltip('Contents and marks'));
      expect(find.byTooltip('Contents and marks').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      final list = tester.getRect(panel);
      expect(list.width, closeTo(250 * ratio, .01));
      expect(list.height, closeTo(460 * ratio, .01));
      expect(scale(find.text('Marks')), closeTo(ratio, .001));
      expect(list.top, greaterThanOrEqualTo(bar.bottom));
      expect(list.overlaps(bar), isFalse);
      await revealControl(tester, find.byTooltip('Hide contents and marks'));
      await tester.tap(find.byTooltip('Hide contents and marks'));
      await wait(tester, 3);
      await revealControl(tester, find.byKey(const ValueKey('pdf-tool')));
      await tester.tap(find.byKey(const ValueKey('pdf-tool')));
      await wait(tester, 3);
      final menu = find.byKey(const ValueKey('pdf-row-menu'));
      expect(scale(menu), closeTo(ratio, .001));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 3);
      await revealControl(tester, find.byTooltip('Search'));
      await tester.tap(find.byTooltip('Search'));
      await wait(tester, 3);
      final search = find.byKey(const ValueKey('pdf-search-field'));
      expect(scale(search), closeTo((_card(id).pictureRect.width / 346).clamp(0, 1), .001));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(tester, 3);
    }
    await close(tester);
  });

  testWidgets('zooming with the PDF tool menu open keeps it attached or closes it', (tester) async {
    final id = await _pinned(tester);
    await openPill(tester, id);
    final button = find.byKey(const ValueKey('pdf-tool'));
    final menu = find.byKey(const ValueKey('pdf-row-menu'));
    await tester.tap(button);
    await wait(tester, 3);
    expect(menu, findsOneWidget);
    core.zoomAt(x: 300, y: 200, factor: .25);
    coreChanged(tester);
    await wait(tester, 5);
    if (menu.evaluate().isNotEmpty) {
      final anchor = tester.getRect(button);
      const scale = 1.0;
      expect(tester.getRect(menu).height / tester.getSize(menu).height, closeTo(scale, .001));
      expect(tester.getRect(menu).right, closeTo(anchor.right, .01));
      expect(tester.getRect(menu).top, closeTo(anchor.bottom + 4 * scale, .01));
    }
    await close(tester);
  });

  testWidgets('expanded PDF tools are independent of the window', (tester) async {
    await _pinned(tester);
    Future<void> choose(String name) async {
      await revealControl(tester, find.byKey(const ValueKey('pdf-tool')));
      await tester.tap(find.byKey(const ValueKey('pdf-tool')));
      await wait(tester, 3);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('pdf-row-menu')), matching: find.byTooltip(name)));
      await wait(tester, 3);
    }
    await choose('Select text');
    for (var i = 0; i < 2; i++) {
      await revealControl(tester, find.byTooltip('Show full length'));
      await tester.tap(find.byTooltip('Show full length'));
      await wait(tester);
      expect(find.byTooltip('Tool for this PDF: Same tool as the canvas'), findsOneWidget);
      await choose('Highlighter');
      expect(find.byTooltip('Tool for this PDF: Highlighter'), findsOneWidget);
      await revealControl(tester, find.byTooltip('Back to window'));
      await tester.tap(find.byTooltip('Back to window'));
      await wait(tester);
      expect(find.byTooltip('Tool for this PDF: Select text'), findsOneWidget);
    }
    await close(tester);
  });

  testWidgets('a saved expanded PDF keeps the canvas cursor across the page edge', (tester) async {
    final id = add();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 3700), isTrue);
    await open(tester, settings: DeviceSettings(canvasFolder: folder.path, pdfTools: {'c1': {id: PdfTool.select}}));
    await openPill(tester, id);
    expect(find.byTooltip('Tool for this PDF: Same tool as the canvas'), findsOneWidget);
    final mouse = TestPointer(8, PointerDeviceKind.mouse, 8);
    for (final tool in ['Hand', 'Pen', 'Eraser', 'Select', 'Shapes']) {
      await tapDockTool(tester, tool);
      await tester.pump();
      await tester.sendEventToBinding(mouse.hover(const Offset(295, 400)));
      await tester.pump();
      final cursor = tester.binding.mouseTracker.debugDeviceActiveCursor(8);
      expect(cursor, isNotNull);
      await tester.sendEventToBinding(mouse.hover(const Offset(305, 400)));
      await tester.pump();
      expect(tester.binding.mouseTracker.debugDeviceActiveCursor(8), cursor, reason: tool);
    }
    await close(tester);
  });

  testWidgets('modified wheel zooms a pinned PDF then the expanded canvas', (tester) async {
    final id = await _pinned(tester);
    final before = _card(id).pictureRect;
    final start = tester.binding.clock.now();
    Future<void> modified(LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(key);
      final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(const Offset(480, 310));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -80), timeStamp: tester.binding.clock.now().difference(start)));
      await wait(tester);
      await tester.sendKeyUpEvent(key);
    }
    await modified(LogicalKeyboardKey.controlLeft);
    expect(_card(id).pictureRect, before);
    expect(pdfs(tester).inUse(id), isFalse);
    await pumpWork(tester, () => core.pdfEmbed(id: id)!.zoom > 1);
    final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
    final zoom = reading.scroll!.zoom;
    await modified(LogicalKeyboardKey.metaLeft);
    expect(reading.scroll!.zoom, greaterThan(zoom));
    expect(_card(id).pictureRect, before);
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    final column = _card(id).pictureRect;
    await modified(LogicalKeyboardKey.controlLeft);
    expect(_card(id).pictureRect.width, greaterThan(column.width));
    await close(tester);
  });

  testWidgets('opening pinned Contents from the pill keeps the panel across a pan without focusing the PDF', (tester) async {
    final id = await _pinned(tester);
    final windows = pdfs(tester);
    final reading = windows.readingOf(id)!;
    final rasters = reading.pdf.rasters!;
    await openPill(tester, id);
    await tester.tap(pillButton(id, 'Contents and marks'));
    await wait(tester, 3);
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(windows.focused, isNull);
    expect(reading.focus.hasFocus, isFalse);
    expect(rasters.shownBytes, greaterThan(0));

    core.pan(dx: 3000, dy: 0);
    coreChanged(tester);
    await pumpWork(tester, () => rasters.shownBytes == 0);
    expect(windows.readingOf(id), same(reading));
    expect(reading.panelOpen, isTrue);
    tester.binding.handleMemoryPressure();
    await wait(tester);
    expect(rasters.bytes, 0);

    core.pan(dx: -3000, dy: 0);
    coreChanged(tester);
    await pumpWork(tester, () => reading.drawn && rasters.shownBytes > 0);
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(windows.focused, isNull);
    expect(reading.focus.hasFocus, isFalse);
    await close(tester);
  });

  testWidgets('Contents and Marks keep wheel, touchpad and finger scrolling inside the panel', (tester) async {
    final id = await _pinned(tester);
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    final before = _card(id).pictureRect;
    for (final tab in ['Contents', 'Marks']) {
      await tester.tap(find.text(tab));
      await wait(tester, 3);
      final at = tester.getCenter(find.byType(PdfPanel));
      for (final dy in [-120.0, 120.0]) {
        await wheel(tester, at, dy);
        expect(_card(id).pictureRect, before);
        final pad = TestPointer(7, PointerDeviceKind.trackpad);
        await tester.sendEventToBinding(pad.panZoomStart(at));
        await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: Offset(0, dy)));
        await tester.sendEventToBinding(pad.panZoomEnd());
        await tester.dragFrom(at, Offset(0, dy));
        await wait(tester);
        expect(_card(id).pictureRect, before);
      }
    }
    await close(tester);
  });

  testWidgets('phone contents clears the gauge even beside a narrow column', (tester) async {
    const size = Size(375, 812);
    core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [24, 130, 280, 430]), isTrue);
    await open(tester, size: size);
    await tapDockTool(tester, 'Hand');
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    await wheel(tester, const Offset(190, 390), 400);
    expect(find.byType(DepthGauge), findsOneWidget);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(find.byType(DepthGauge), findsNothing);
    await revealControl(tester, find.byTooltip('Hide contents and marks'));
    await tester.tap(find.byTooltip('Hide contents and marks'));
    await wait(tester, 3);
    expect(find.byType(DepthGauge), findsOneWidget);
    await close(tester);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('PDF length switch, exclusive bars and one undo at $width', (tester) async {
      final size = Size(width, 800);
      final w = width < 600 ? width - 16 : 540.0;
      core.EmbedFrame card() => core.frame(width: width, height: 800, frameIntervalUs: BigInt.zero).pinned.single;
      core.frame(width: width, height: 800, frameIntervalUs: BigInt.zero);
      final rect = [(width - w) / 2, 130.0, w, 500.0];
      final id = core.addPdf(name: 'Outline', original: false, link: 'outline.pdf', pages: [(0, 12)], rect: rect)!;
      expect(core.pinEmbed(id: id, shown: rect), isTrue);
      core.keepPdfMarksInCanvas(id: id, stay: true);
      await open(tester, size: size);
      await tapDockTool(tester, 'Hand');
      await wait(tester, 3);
      final before = card().rect;
      final grow = find.byTooltip('Show full length');
      final back = find.byTooltip('Back to window');
      await openPill(tester, id);
      final target = pillOf(id);
      final face = faceOf(id);
      await revealControl(tester, grow);
      expect(grow, findsOneWidget);
      await tester.tap(grow);
      await wait(tester);
      expect(card().fullLength, isTrue);
      expect(card().rect.take(3), before.take(3));
      expect(target, findsOneWidget);
      expect(face, findsOneWidget);
      expect(find.text('Use'), findsNothing);
      await revealControl(tester, find.byKey(const ValueKey('pdf-tool')));
      expect(find.byKey(const ValueKey('pdf-tool')), findsOneWidget);
      expect(tester.getSize(back), const Size(48, 48));
      if (find.byType(MenuItemButton).evaluate().isNotEmpty) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settlePill(tester);
      }
      await revealControl(tester, back);
      await tester.tap(back);
      await wait(tester);
      expect(card().rect, before);
      await revealControl(tester, grow);
      await tester.tap(grow);
      await wait(tester);
      final pan = await tester.startGesture(const Offset(100, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      for (final dy in [100.0, 50.0, 200.0, -80.0]) {
        await pan.moveBy(Offset(0, -dy));
        await wait(tester, 3);
        expect(target, findsOneWidget);
        expect(face, findsOneWidget);
      }
      await pan.up();
      await wait(tester, 3);
      expect(face, findsOneWidget);
      final tool = find.byKey(const ValueKey('pdf-tool'));
      await revealControl(tester, tool);
      expect((Offset.zero & size).contains(tester.getCenter(tool)), isTrue);
      await tester.tap(tool);
      await wait(tester, 3);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('pdf-row-menu')), matching: find.byTooltip('Highlighter')));
      await wait(tester, 3);
      if (find.byType(MenuItemButton).evaluate().isNotEmpty) {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settlePill(tester);
      }
      await tester.dragFrom(Offset(width / 2, 200), const Offset(65, 0), kind: PointerDeviceKind.mouse);
      await wait(tester);
      expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.highlighter);
      core.undo();
      coreChanged(tester);
      await wait(tester, 3);
      await revealControl(tester, find.byTooltip('Contents and marks'));
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      expect(find.byType(PdfPanel), findsOneWidget);
      expect(tester.getRect(find.byType(PdfPanel)).overlaps(tester.getRect(face)), isFalse);
      core.undo();
      expect(card().fullLength, isFalse);
      await close(tester);
    });
  }

  testWidgets('full length PDF fits the first page and drops controls by layout width', (tester) async {
    final id = add(pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 9000), isTrue);
    await open(tester);
    for (final w in [340.0, 339.0, 220.0, 219.0, 98.0, 97.0, 56.0, 55.0]) {
      expect(core.resizePinnedEmbed(id: id, rect: [300, 180, w, w * 9000 / 540], commit: true), isTrue);
      final pan = await tester.startGesture(const Offset(900, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await pan.moveBy(const Offset(10, 0));
      await pan.up();
      await wait(tester, 3);
      await openPill(tester, id);
      expect(tester.getSize(faceOf(id)).height, 38);
      for (final name in ['Contents and marks', 'Go to page', 'Search', 'Back to window']) {
        expect(find.byTooltip(name), findsOneWidget);
      }
      expect(find.byKey(ValueKey('embed-title-$id')), findsOneWidget);
    }
    await close(tester);
  });

  testWidgets('a PDF opened partway down keeps the line through a length change', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfView(id: id, page: 3, down: 0.25, across: 0, zoom: 1), isTrue);
    await open(tester);
    final before = _card(id).pictureRect;
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    final after = _card(id).pictureRect;
    expect(after.top, closeTo(before.top - 3.25 * (12 + 516 * 600 / 440), 0.01));
    expect(pillOf(id), findsOneWidget);
    await revealControl(tester, find.byTooltip('Back to window'));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester);
    expect(_card(id).pictureRect, before);
    final saved = core.pdfEmbed(id: id)!;
    expect((saved.page, saved.down), (3, 0.25));
    await close(tester);
  });

  testWidgets('the full length title moves the book and the first corner scales every sheet', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [310, 90, 360, 440], width: 360), isTrue);
    expect(core.setPdfLength(id: id, height: 5733), isTrue);
    await open(tester);
    final before = _card(id).pictureRect;
    await openPill(tester, id);
    final title = gripOf(id);
    await tester.drag(title, const Offset(80, 25), kind: PointerDeviceKind.mouse);
    await wait(tester, 6);
    final moved = _card(id).pictureRect;
    expect(moved.left, closeTo(before.left + 80, 1));
    expect(moved.top, closeTo(before.top + 25, 1));
    expect(moved.size, before.size);
    final corner = find.byKey(ValueKey('pinned-resize-$id'));
    expect(tester.getCenter(corner).dy, closeTo(moved.top + (12 + 516 * 600 / 440) * 360 / 540, 1));
    await tester.drag(corner, const Offset(60, 80), kind: PointerDeviceKind.mouse);
    await wait(tester, 6);
    final resized = _card(id).pictureRect;
    expect(resized.width, greaterThan(moved.width));
    expect(resized.topLeft, moved.topLeft);
    expect(resized.height / resized.width, closeTo(moved.height / moved.width, 1e-9));
    await close(tester);
  });

  testWidgets('the switch works on a pinned PDF and warns before undoing growth over another note', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.startText(x: 410, y: 1200), isTrue);
    expect(core.addStyledText(text: 'Margin', color: 0xff000000, size: 20, wrap: 0, width: 100, height: 40), isNotNull);
    await open(tester);
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 6);
    expect(pdfs(tester).inUse(id), isFalse);
    expect(find.textContaining('Nothing was moved.'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await wait(tester, 6);
    expect(_card(id).fullLength, isFalse);
    expect(pdfs(tester).inUse(id), isFalse);
    await close(tester);
  });

  testWidgets('a zoomed window restores its reading place before and after moving along the column', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfView(id: id, page: 3, down: 0.25, across: 0.25, zoom: 2), isTrue);
    await open(tester);
    final before = _card(id).pictureRect;
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 5);
    expect(_card(id).pictureRect.top, closeTo(before.top - 3.25 * (12 + 516 * 600 / 440) + before.height * 0.2, 0.01));
    await revealControl(tester, find.byTooltip('Back to window'));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 5);
    final saved = core.pdfEmbed(id: id)!;
    expect((saved.page, saved.down, saved.across, saved.zoom), (3, 0.25, 0.25, 2));
    await revealControl(tester, find.byTooltip('Show full length'));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 5);
    final pan = await tester.startGesture(const Offset(900, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await pan.moveBy(const Offset(0, -1440));
    await pan.up();
    await wait(tester, 5);
    await revealControl(tester, find.byTooltip('Back to window'));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 5);
    expect(core.pdfEmbed(id: id)!.page, 5);
    expect(pdfs(tester).readingOf(id)!.place.page, 5);
    expect(_card(id).pictureRect.size, before.size);
    await close(tester);
  });

  testWidgets('page canvases and floating PDFs have no length switch', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    final floating = core.addPdf(name: 'Second', original: false, link: 'outline.pdf', pages: [(2, 5)], rect: [880, 150, 300, 420])!;
    await open(tester);
    expect(find.byType(PdfPagesView), findsNWidgets(2));
    expect(pdfs(tester).focused, isNull);
    for (final target in [id, floating]) {
      await openSettings(tester, target);
      expect(gripOf(target), findsOneWidget);
      expect(find.text('Use'), findsNothing);
      expect(find.byTooltip('Show full length'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settlePill(tester);
    }
    await close(tester);
  });

  testWidgets('the side field, search and return buttons keep the column out of Use', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 8600), isTrue);
    core.pan(dx: 0, dy: -1420);
    await open(tester);
    await revealControl(tester, find.byTooltip('Go to page'));
    await tester.tap(find.byTooltip('Go to page'));
    await wait(tester, 3);
    expect(find.byKey(const ValueKey('pdf-page-field')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 5);
    expect(find.byKey(const ValueKey('pdf-search-field')), findsOneWidget);
    expect(pdfs(tester).inUse(id), isFalse);
    await revealControl(tester, find.byTooltip('Back to window'));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 6);
    expect(pdfs(tester).inUse(id), isFalse);
    expect(_card(id).fullLength, isFalse);
    await close(tester);
  });

  test('a full length PDF keeps fractional coordinates and reopens with its original window', () async {
    final id = add(pages: [(0, 20000)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfView(id: id, page: 123, down: 0.25, across: 0.5, zoom: 2), isTrue);
    final window = _card(id);
    final canvas = List.filled(16, 1);
    final before = await core.saveDocument(canvasId: canvas);
    expect(core.setPdfLength(id: id, height: 10001000.375), isTrue);
    final bytes = await core.saveDocument(canvasId: canvas);
    expect(bytes[4], 15);
    await core.openDocument(bytes: bytes);
    expect(_card(id).fullLength, isTrue);
    expect(core.resizePinnedEmbed(id: id, rect: [300, -10000000.25, 540, 10001000.375], commit: true), isTrue);
    final page = _card(id).pictureRect;
    expect(page.top, closeTo(-10000000.25, 0.1));
    expect(page.bottom, closeTo(1000.125, 0.1));
    core.undo();
    expect(core.setPdfLength(id: id), isTrue);
    expect(_card(id).rect, window.rect);
    expect(core.pdfEmbed(id: id)!.page, 123);
    expect(await core.saveDocument(canvasId: canvas), before);
  });

  Future<void> findText(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 5);
  }

  for (final inside in [false, true]) {
    testWidgets('pointer decides Ctrl F with PDF in use inside $inside', (tester) async {
      final id = await _pinned(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      final center = tester.getCenter(find.byType(PdfPagesView));
      await mouse.addPointer(location: center);
      await mouse.down(center);
      await mouse.up();
      await tester.pump();
      expect(pdfs(tester).focused, id);
      await mouse.moveTo(Offset(inside ? 500 : 1050, 400));
      await findText(tester);
      expect(find.byKey(const ValueKey('pdf-search-field')), inside ? findsOneWidget : findsNothing);
      expect(find.text('Search this canvas'), inside ? findsNothing : findsOneWidget);
      await mouse.removePointer();
      await close(tester);
    });
  }

  testWidgets('outside touch targets canvas after using PDF', (tester) async {
    await _pinned(tester);
    await click(tester, tester.getCenter(find.byType(PdfPagesView)));
    await tester.tapAt(const Offset(1050, 400));
    await findText(tester);
    expect(find.text('Search this canvas'), findsOneWidget);
    await close(tester);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('canvas search placement at $width', (tester) async {
      await open(tester, size: Size(width, 850));
      await findText(tester);
      expect(find.text('Search this canvas'), findsOneWidget);
      final bar = tester.getRect(find.byKey(const ValueKey('command-bar')));
      expect(bar.top, greaterThanOrEqualTo(56));
      expect(bar.right, greaterThan(width - 100));
      if (width == 375) expect(bar.width, greaterThan(340));
      await close(tester);
    });
  }

  testWidgets('repeat Ctrl F selects words and follows the mouse between searches', (tester) async {
    await _pinned(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(const Offset(520, 400));
    await findText(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    await tester.enterText(field, 'test');
    await findText(tester);
    expect(tester.widget<TextField>(field).controller!.selection, const TextSelection(baseOffset: 0, extentOffset: 4));
    await mouse.moveTo(const Offset(1050, 400));
    await findText(tester);
    expect(field, findsNothing);
    final canvas = find.descendant(of: find.byKey(const ValueKey('command-bar')), matching: find.byType(TextField));
    await tester.enterText(canvas, 'text');
    await findText(tester);
    expect(tester.widget<TextField>(canvas).controller!.selection, const TextSelection(baseOffset: 0, extentOffset: 4));
    await mouse.moveTo(const Offset(520, 400));
    await findText(tester);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await mouse.removePointer();
    await close(tester);
  });

  testWidgets('pinned search closes on zoom and fits its window when reopened at each zoom', (tester) async {
    final id = await _pinned(tester);
    await click(tester, tester.getCenter(find.byType(PdfPagesView)));
    await findText(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    await tester.enterText(field, 'test');
    for (final factor in [.5, .5, 4.0]) {
      core.zoomAt(x: 500, y: 300, factor: factor);
      coreChanged(tester);
      await wait(tester, 3);
      expect(field, findsNothing);
      await click(tester, tester.getCenter(find.byType(PdfPagesView)));
      await findText(tester);
      final title = _card(id).pictureRect;
      final search = tester.getRect(find.ancestor(of: field, matching: find.byType(Material)).first);
      final scale = (title.width / 346).clamp(0, 1);
      expect(search.height, closeTo(48 * scale, .01));
      expect(search.left, greaterThanOrEqualTo(title.left));
      expect(search.right, lessThanOrEqualTo(title.right));
      expect(search.top, closeTo(title.top + 8 * scale, .01));
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    }
    await close(tester);
  });

  testWidgets('a pan outside and a tool choice keep search open, a pen stroke or pinch zoom dismisses it', (tester) async {
    await _pinned(tester);
    await click(tester, tester.getCenter(find.byType(PdfPagesView)));
    await findText(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    final first = await tester.startGesture(const Offset(940, 320));
    final second = await tester.startGesture(const Offset(1040, 320));
    await first.moveBy(const Offset(10, 0));
    await second.moveBy(const Offset(10, 0));
    await second.up();
    await first.up();
    await wait(tester, 4);
    expect(field, findsOneWidget);
    await revealControl(tester, find.byKey(const ValueKey('pdf-tool')));
    await tester.tap(find.byKey(const ValueKey('pdf-tool')));
    await wait(tester, 3);
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('pdf-row-menu')), matching: find.byTooltip('Pen')));
    await wait(tester, 3);
    expect(field, findsOneWidget);
    final left = await tester.startGesture(const Offset(940, 320));
    final right = await tester.startGesture(const Offset(1040, 320));
    await left.moveBy(const Offset(-20, 0));
    await right.moveBy(const Offset(20, 0));
    await right.up();
    await left.up();
    await wait(tester, 4);
    expect(field, findsNothing);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    expect(field, findsOneWidget);
    final before = core.debugSessionStats().strokeCount;
    final pen = await tester.startGesture(const Offset(980, 400), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(45, 0));
    await pen.up();
    await wait(tester, 4);
    expect(field, findsNothing);
    expect(core.debugSessionStats().strokeCount, before + BigInt.one);
    await close(tester);
  });

  testWidgets('a floating PDF keeps search for inside presses and dismisses it outside', (tester) async {
    add();
    await open(tester);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 4);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    await tester.tapAt(const Offset(500, 400));
    await wait(tester, 3);
    expect(field, findsOneWidget);
    await tester.tapAt(const Offset(1050, 400));
    await wait(tester, 3);
    expect(field, findsNothing);
    await close(tester);
  });

  testWidgets('outside tap closes PDF search', (tester) async {
    await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    await click(tester, tester.getCenter(find.byType(PdfPagesView)));
    await findText(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await tester.tapAt(const Offset(1050, 500));
    await wait(tester, 5);
    expect(field, findsNothing);
    await close(tester);
  });

  testWidgets('search closes when its PDF leaves the viewport', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    await click(tester, tester.getCenter(find.byType(PdfPagesView)));
    await findText(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    final pan = await tester.startGesture(const Offset(1050, 500), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await pan.moveBy(const Offset(-330, 0));
    await pan.up();
    await wait(tester, 5);
    await tester.enterText(field, 'evict');
    await wait(tester, 40);
    expect(_card(id).pictureRect.left, closeTo(-30, 1));
    final far = await tester.startGesture(const Offset(1050, 500), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await far.moveBy(const Offset(-2000, 0));
    await far.up();
    await wait(tester, 5);
    expect(core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).pinned, isEmpty);
    expect(field, findsNothing);
    await close(tester);
  });


  testWidgets('a pinned PDF scrolls in place, and its picture shows the pages where they were left', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final place = _card(id).pictureRect;
    final inner = Rect.fromLTRB(place.left + 20, place.top + 20, place.right - 60, place.bottom - 60);
    final first = await _pixels(tester, inner);
    await click(tester, place.center);
    expect(_difference(first, await _pixels(tester, inner)), lessThan(2), reason: 'the picture showed the same page');
    expect(pdfs(tester).inUse(id), isTrue);
    expect(tester.getRect(find.byType(PdfPagesView)), rectMoreOrLessEquals(place, epsilon: 1));
    final view = core.zoomReadout();
    await wheel(tester, place.center, 690);
    await _pageInMenu(tester, id, '4');
    expect(core.zoomReadout(), view);
    expect(_card(id).pictureRect, place, reason: 'the canvas stays still');
    final used = await _pixels(tester, inner);
    await click(tester, const Offset(1050, 500));
    expect(pdfs(tester).focused, isNull);
    expect(_difference(await _pixels(tester, inner), used), lessThan(5), reason: 'the new picture is there at once');
    await wait(tester);
    expect(find.byType(PdfPagesView), findsOneWidget);
    await _pageInMenu(tester, id, '4');
    final saved = core.pdfEmbed(id: id)!;
    expect((saved.page, saved.down > 0), (2, true), reason: 'the place is saved from the top edge');
    final rested = await _pixels(tester, inner);
    expect(_difference(rested, used), lessThan(5));
    expect(_difference(rested, first), greaterThan(5));
    await close(tester);
  });

  testWidgets('a canvas that opens with a pinned PDF shows its pages at once', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final place = _card(id).pictureRect;
    final paper = await _pixels(tester, Rect.fromLTWH(place.right - 60, place.top + 100, 20, 20));
    expect(paper.toSet(), {255}, reason: "white paper, not the message that it can't be shown");
    await close(tester);
  });

  testWidgets('a canvas that opens with a scrolled PDF names the page that fills it', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.setPdfView(id: id, page: 2, down: .9, across: 0, zoom: 1), isTrue);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await open(tester);
    await wait(tester);
    await _pageInMenu(tester, id, '4');
    await click(tester, _card(id).pictureRect.center);
    await _pageInMenu(tester, id, '4');
    await close(tester);
  });

  testWidgets('text in a pinned PDF is selected and highlighted at any zoom, with the buttons beside it', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], pdfTool: PdfTool.canvas);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await wait(tester, 3);
    expect(find.byType(PdfPagesView), findsOneWidget);
    final popup = find.byKey(const ValueKey('pdf-popup'));
    Future<double> lineAt(double zoom) async {
      final page = _card(id).pictureRect;
      await tester.dragFrom(page.topLeft + const Offset(60, 40) * zoom, const Offset(300, 60) * zoom, kind: PointerDeviceKind.mouse);
      await wait(tester);
      return tester.getRect(popup).bottom + 8 - page.top;
    }
    final line = await lineAt(1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    core.zoomAt(x: 570, y: 199, factor: 1.4);
    await wait(tester);
    expect(pdfs(tester).inUse(id), isFalse);
    expect(await lineAt(1.4), closeTo(line * 1.4, .5), reason: 'the buttons sit on the chosen line');
    final page = _card(id).pictureRect;
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester);
    expect(pdfs(tester).inUse(id), isTrue);
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), contains(PdfTextMark));
    expect(core.canUndo(), isTrue);
    await close(tester);
  });

  testWidgets('Escape lets go of the text first and then gives the keyboard back while pages stay interactive', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final page = _card(id).pictureRect;
    await openPill(tester, id);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 5);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    expect(_ring, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    expect(_ring, findsNothing);
    expect(pdfs(tester).inUse(id), isTrue);
    expect(pdfs(tester).focused, isNull);
    await selectSome(tester, page);
    expect(find.byKey(const ValueKey('pdf-popup')), findsOneWidget);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  for (final scale in [1.0, 0.75]) {
    testWidgets('a PDF stays in use, as it was left, while the canvas is drawn on, moved and undone at a UI scale of $scale', (tester) async {
      final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], uiScale: scale, pdfTool: PdfTool.canvas);
      final page = _card(id, uiScale: scale).pictureRect;
      int strokes() => core.debugSessionStats().strokeCount.toInt();
      Future<void> stroke(Offset from, Offset by) async {
        final pen = await tester.startGesture(from * scale, kind: PointerDeviceKind.mouse);
        for (final part in [.3, .6, 1.0]) {
          await pen.moveTo((from + by * part) * scale);
          await tester.pump();
          expect(find.text('Use'), findsNothing);
        }
        await pen.up();
        await wait(tester, 3);
      }
      await click(tester, tester.getCenter(find.byType(PdfPagesView)));
      await revealControl(tester, find.byTooltip('Contents and marks'));
      await tester.tap(find.byTooltip('Contents and marks'));
      await wheel(tester, page.center * scale, 690);
      expect(pdfs(tester).readingOf(id)?.page, 3);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await wait(tester, 3);
      final outside = page.centerLeft - const Offset(150, 0);
      await stroke(outside, const Offset(60, 30));
      expect(strokes(), 1, reason: 'the first stroke outside is drawn at once');
      expect(_ring, findsNothing);
      await stroke(outside, page.centerRight + const Offset(60, 0) - outside);
      expect(strokes(), 2, reason: 'a stroke that crosses the PDF stays on the canvas');
      expect(await marksIn(tester, 3), isEmpty);
      final reading = pdfs(tester).readingOf(id)!;
      final rasters = reading.pdf.rasters!;
      expect(rasters.shownBytes, greaterThan(0));
      core.pan(dx: 3000, dy: 0);
      coreChanged(tester);
      await pumpWork(tester, () => rasters.shownBytes == 0);
      expect(pdfs(tester).readingOf(id), same(reading));
      core.pan(dx: -3000, dy: 0);
      coreChanged(tester);
      await pumpWork(tester, () => rasters.shownBytes > 0 && reading.drawn);
      expect(pdfs(tester).focused, isNull);
      await undo(tester);
      await undo(tester, redo: true);
      expect(pdfs(tester).inUse(id), isTrue);
      expect(pdfs(tester).readingOf(id)?.page, 3);
      expect(find.byType(PdfPanel), findsOneWidget);
      await stroke(page.center + const Offset(60, 0), const Offset(80, 40));
      await wait(tester, 100);
      expect(strokes(), 2, reason: 'a press inside goes to the PDF without Use');
      expect(pdfs(tester).focused, id);
      expect(await marksIn(tester, 3), hasLength(1));
      await stroke(outside, const Offset(0, 60));
      expect(strokes(), 3);
      await undo(tester);
      expect(strokes(), 2, reason: 'undo takes the last stroke on the canvas');
      await undo(tester);
      await wait(tester, 100);
      expect(strokes(), 2);
      expect(await marksIn(tester, 3), isEmpty, reason: 'and then the mark in the PDF');
      await undo(tester);
      expect(strokes(), 1);
      core.zoomAt(x: 0, y: 0, factor: 1.2);
      coreChanged(tester);
      await wait(tester, 3);
      expect(pdfs(tester).inUse(id), isFalse);
      expect(find.byType(PdfPanel), findsNothing);
      await close(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('ink and a picture over a PDF in use show above it while drawn and after', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], pdfTool: PdfTool.canvas);
    final page = _card(id).pictureRect;
    final on = page.centerRight - const Offset(60, 0);
    final rect = [on.dx - 40, on.dy - 60, 200.0, 200.0];
    final high = core.addWeb(name: 'high.example', address: 'https://high.example/', rect: rect)!;
    expect(core.pinWeb(id: high, shown: rect, png: await webPicturePng(tester)), isTrue);
    coreChanged(tester);
    await wait(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await wait(tester, 3);
    Future<Color> at(Offset point) async {
      final pixel = await _pixels(tester, Rect.fromLTWH(point.dx.roundToDouble(), point.dy.roundToDouble(), 1, 1));
      return Color.fromARGB(255, pixel[0], pixel[1], pixel[2]);
    }
    const ink = Color(0xFF202020);
    expect(await at(Offset(page.left + 20, page.center.dy)), isNot(ink));
    expect(await at(on + const Offset(20, 40)), webPicture);
    final outside = page.centerLeft - const Offset(150, 0);
    final pen = await tester.startGesture(outside, kind: PointerDeviceKind.mouse);
    for (final x in [page.left + 40, page.center.dx, on.dx + 30]) {
      await pen.moveTo(Offset(x, outside.dy));
      await tester.pump();
    }
    await wait(tester, 1);
    for (final done in [false, true]) {
      if (done) {
        await pen.up();
        await wait(tester, 3);
      }
      for (final x in [page.left + 20, page.center.dx, on.dx]) {
        expect([for (final y in [-1, 0, 1]) await at(Offset(x, outside.dy + y))], contains(ink), reason: 'done $done at $x');
      }
      expect(await at(on + const Offset(20, 40)), webPicture);
    }
    expect(find.byType(PdfPagesView), findsOneWidget);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('two PDFs are in use together, each with its picked text and its open note', (tester) async {
    final first = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: first, shown: [140, 130, 420, 430]), isTrue);
    final second = add(link: 'outline.pdf', pages: [(0, 5)]);
    expect(core.pinEmbed(id: second, shown: [620, 130, 420, 430]), isTrue);
    await open(tester);
    expect(find.byType(PdfPagesView), findsNWidgets(2));
    expect(pdfs(tester).focused, isNull);
    expect(find.text('Done'), findsNothing);
    await tester.tap(find.byTooltip('Select'));
    await wait(tester, 3);
    await selectSome(tester, _card(first).pictureRect);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 3);
    final note = find.byKey(const ValueKey('pdf-note'));
    await tester.enterText(note, 'half a thought');
    await wait(tester, 3);
    await tester.tapAt(const Offset(1130, 600), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    await tester.tapAt(_card(second).pictureRect.center, kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.widget<TextField>(note).controller!.text, 'half a thought');
    await openPill(tester, first);
    expect([first, second].every(pdfs(tester).inUse), isTrue);
    expect(find.text('Done'), findsOneWidget, reason: 'only the note');
    await tester.tap(find.text('Done'));
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).whereType<PdfNoteMark>().single.text, 'half a thought');
    expect(note, findsNothing);
    expect(pdfs(tester).inUse(second), isTrue);
    await close(tester);
  });

  testWidgets('leaving the canvas writes the marks and the open note of a PDF in use', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], onBack: () {}, pdfTool: PdfTool.canvas);
    await tester.tap(find.byTooltip('Select'));
    await wait(tester, 3);
    await selectSome(tester, _card(id).pictureRect);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 3);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'kept');
    await tester.tapAt(const Offset(130, 600), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.tap(find.byTooltip('Back'));
    await wait(tester, 5);
    await close(tester);
    expect((await marksIn(tester, 2)).whereType<PdfNoteMark>().single.text, 'kept');
  });

  testWidgets('Zooming with text still selected takes its buttons away too', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, _card(id).pictureRect);
    expect(find.byKey(const ValueKey('pdf-popup')), findsOneWidget);
    core.zoomAt(x: 570, y: 400, factor: 1.2);
    coreChanged(tester);
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    expect(pdfs(tester).inUse(id), isFalse);
    await close(tester);
  });

  testWidgets('the first pen stroke draws ink in a pinned PDF', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], pdfTool: PdfTool.canvas);
    final original = file().readAsBytesSync();
    expect(core.keepPdfMarksInCanvas(id: id, stay: true), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await wait(tester, 3);
    await tester.dragFrom(_card(id).pictureRect.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester, 60);
    expect(pdfs(tester).focused, id);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    expect(core.canUndo(), isTrue);
    expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.pen);
    expect(file().readAsBytesSync(), original);
    await close(tester);
    expect(file().readAsBytesSync(), original);
  });

  testWidgets('the lower corners of a selected pinned PDF resize it, each in one step', (tester) async {
    final id = await _pinned(tester);
    final before = _card(id);
    expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing, reason: 'nothing is selected');
    core.setTool(tool: core.Tool.select);
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await wait(tester, 3);
    expect(find.bySemanticsLabel(RegExp('^Resize|^Reshape')), findsNWidgets(2), reason: 'one set of corners');
    await tester.drag(find.byKey(ValueKey('pinned-scale-$id')), const Offset(-108, 0), kind: PointerDeviceKind.mouse);
    await wait(tester, 5);
    expect(find.byType(PdfPagesView), findsOneWidget);
    expect(pdfs(tester).focused, isNull);
    final scaled = _card(id);
    expect(scaled.pageWidth, 540);
    expect(scaled.pictureRect.right, closeTo(before.pictureRect.right, .01));
    expect(scaled.pictureRect.width, greaterThan(before.pictureRect.width + 40));
    expect(scaled.pictureRect.size.aspectRatio, closeTo(before.pictureRect.size.aspectRatio, .001));
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await wait(tester, 3);
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(120, -60), kind: PointerDeviceKind.mouse);
    await wait(tester);
    expect(pdfs(tester).focused, isNull);
    final wider = _card(id);
    expect(wider.pictureRect.topLeft, offsetMoreOrLessEquals(scaled.pictureRect.topLeft, epsilon: .01));
    expect(wider.pictureRect.width, closeTo(scaled.pictureRect.width + 120, .01));
    expect(wider.pictureRect.height, closeTo(scaled.pictureRect.height - 60, .01));
    expect(wider.pageZoom, closeTo(scaled.pageZoom, .0001), reason: 'the text keeps its size');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester);
    await undo(tester);
    expect(_card(id).pictureRect, rectMoreOrLessEquals(scaled.pictureRect, epsilon: .01));
    await undo(tester);
    expect(_card(id).pictureRect, rectMoreOrLessEquals(before.pictureRect, epsilon: .01));
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  for (final scale in [1.0, 0.75]) {
    testWidgets('a PDF scrolls under the wheel and the touchpad without taking focus, at a UI scale of $scale', (tester) async {
      final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], uiScale: scale);
      final card = _card(id, uiScale: scale).pictureRect;
      final place = Rect.fromLTRB(card.left * scale, card.top * scale, card.right * scale, card.bottom * scale);
      final inner = Rect.fromLTRB(place.left + 20, place.top + 20, place.right - 60, place.bottom - 60);
      final first = await _pixels(tester, inner);
      final focus = FocusManager.instance.primaryFocus;
      final state = (core.zoomReadout(), core.canUndo());
      expect(core.pdfEmbed(id: id)!.down, 0);
      final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(place.center);
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 690)));
      await tester.pump();
      final immediate = await _pixels(tester, inner);
      await pumpWork(tester, () => pdfs(tester).readingOf(id)!.drawn && pdfs(tester).readingOf(id)!.page == 3);
      await tester.pump();
      expect((core.zoomReadout(), core.canUndo()), state);
      expect(_card(id, uiScale: scale).pictureRect, card, reason: 'the canvas stays still');
      expect(pdfs(tester).inUse(id), isFalse);
      expect(_ring, findsNothing);
      expect(FocusManager.instance.primaryFocus, focus);
      final scrolled = await _pixels(tester, inner);
      expect(_difference(scrolled, first), greaterThan(5));
      expect([_difference(immediate, first), _difference(immediate, scrolled)], contains(0),
          reason: 'The first wheel frame shows either the previous page or the newly drawn page in full');
      await pumpWork(tester, () => core.pdfEmbed(id: id)!.down > 0);
      final saved = core.pdfEmbed(id: id)!;
      expect((saved.page, saved.down > 0), (2, true));
      await tester.tap(pillOf(id), kind: PointerDeviceKind.mouse);
      await settlePill(tester);
      await _pageInMenu(tester, id, '4');
      await tester.tap(gripOf(id));
      await settlePill(tester);
      final rested = await _pixels(tester, inner);
      expect(_difference(rested, scrolled), lessThan(_difference(rested, first) / 2), reason: 'the new picture is there at once');

      final pad = TestPointer(7, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(place.center));
      await tester.sendEventToBinding(pad.panZoomUpdate(place.center, pan: Offset(0, 1500 * scale)));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await pumpWork(tester, () => core.pdfEmbed(id: id)!.down == 0);
      await wait(tester, 150);
      expect(find.byType(PdfPagesView), findsOneWidget);
      expect(pdfs(tester).focused, isNull);
      await close(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('secondary click leaves focus alone and a clicked PDF releases its pages offscreen', (tester) async {
    final id = await _pinned(tester);
    final place = _card(id).pictureRect;
    final windows = pdfs(tester);
    await tester.tapAt(place.center, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await tester.pump();
    expect(windows.focused, isNull);
    expect(windows.readingOf(id)!.focus.hasFocus, isFalse);
    await click(tester, place.center);
    expect(windows.focused, id);
    core.pan(dx: 3000, dy: 0);
    coreChanged(tester);
    await wait(tester, 5);
    expect(windows.focused, isNull);
    expect(windows.readingOf(id), isNull);
    expect(find.byType(PdfPagesView, skipOffstage: false), findsNothing);
    core.pan(dx: -3000, dy: 0);
    coreChanged(tester);
    await wait(tester);
    expect(windows.readingOf(id)!.focus.hasFocus, isFalse);
    await click(tester, place.center);
    expect(windows.focused, id);
    await close(tester);
  });

  testWidgets('a pinned PDF that cannot be shown leaves the wheel to the canvas', (tester) async {
    final id = await _pinned(tester, link: 'gone.pdf');
    final place = _card(id).pictureRect;
    await wheel(tester, place.center, 40);
    expect(_card(id).pictureRect.width, lessThan(place.width));
    await close(tester);
  });

  testWidgets('two fingers on a touchpad scroll a PDF in use', (tester) async {
    final id = await _pinned(tester);
    final place = _card(id).pictureRect;
    final pad = TestPointer(7, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(place.center));
    await tester.sendEventToBinding(pad.panZoomUpdate(place.center, pan: const Offset(0, -900)));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await wait(tester);
    await _pageInMenu(tester, id, '4');
    final zoom = pdfs(tester).readingOf(id)!.scroll!.zoom;
    await tester.sendEventToBinding(pad.panZoomStart(place.center));
    await tester.sendEventToBinding(pad.panZoomUpdate(place.center, scale: 1.3));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await wait(tester);
    expect(pdfs(tester).readingOf(id)!.scroll!.zoom, greaterThan(zoom));
    expect(pdfs(tester).focused, isNull);
    expect(_card(id).pictureRect, place);
    await close(tester);
  });

  testWidgets('Search opens directly from the pinned bar', (tester) async {
    await _pinned(tester);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-search-field')), findsOneWidget);
    expect(find.text('Done'), findsNothing);
    await close(tester);
  });
}
