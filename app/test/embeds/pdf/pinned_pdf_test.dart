import 'dart:ui' as ui;

import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults, PdfTool;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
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

Future<void> _use(WidgetTester tester) async {
  await tester.tap(find.text('Use'));
  await wait(tester);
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

  testWidgets('phone contents clears the gauge even beside a narrow column', (tester) async {
    const size = Size(375, 812);
    core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [24, 130, 280, 430]), isTrue);
    await open(tester, size: size);
    await tester.tap(find.byTooltip('Hand'));
    await wait(tester, 3);
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    await wheel(tester, const Offset(190, 390), 400);
    expect(find.byType(DepthGauge), findsOneWidget);
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(find.byType(DepthGauge), findsNothing);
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
      await open(tester, size: size);
      await tester.tap(find.byTooltip('Hand'));
      await wait(tester, 3);
      final before = card().rect;
      final grow = find.byTooltip('Show full length');
      final back = find.byTooltip('Back to window');
      final top = find.byKey(ValueKey('pdf-top-$id'));
      final side = find.byKey(ValueKey('pdf-side-$id'));
      expect(grow, findsOneWidget);
      await tester.tap(grow);
      await wait(tester);
      expect(card().fullLength, isTrue);
      expect(card().rect.take(3), before.take(3));
      expect(top, findsOneWidget);
      expect(side, findsNothing);
      expect(find.text('Use'), findsNothing);
      expect(find.byKey(const ValueKey('pdf-tool')), findsNothing);
      expect(tester.getSize(back), const Size(48, 48));
      await tester.tap(back);
      await wait(tester);
      expect(card().rect, before);
      await tester.tap(grow);
      await wait(tester);
      final pan = await tester.startGesture(const Offset(100, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      for (final dy in [100.0, 50.0, 200.0, -80.0]) {
        await pan.moveBy(Offset(0, -dy));
        await wait(tester, 3);
        expect(top.evaluate().length + side.evaluate().length, 1);
        expect(back, findsOneWidget);
      }
      await pan.up();
      await wait(tester, 3);
      expect(side, findsOneWidget);
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      expect(find.byType(PdfPanel), findsOneWidget);
      expect(tester.getRect(find.byType(PdfPanel)).overlaps(tester.getRect(side)), isFalse);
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
      final top = find.byKey(ValueKey('pdf-top-$id'));
      final height = (w * 688 / 540 / 8).clamp(0.0, embedBarHeight);
      final width = w * embedBarHeight / height;
      if (w < 56) {
        expect(top, findsNothing);
      } else {
        expect(tester.getSize(top), within(distance: .01, from: Size(w, height)));
      }
      expect(find.byTooltip('Contents and marks'), w >= 56 && width >= 340 ? findsOneWidget : findsNothing);
      expect(find.byTooltip('Go to page'), w >= 56 && width >= 340 ? findsOneWidget : findsNothing);
      expect(find.byKey(ValueKey('embed-title-$id')), w >= 56 && width >= 220 ? findsOneWidget : findsNothing);
      expect(find.byTooltip('Search'), w >= 56 && width >= 98 ? findsOneWidget : findsNothing);
      expect(find.byTooltip('Back to window'), w >= 56 ? findsOneWidget : findsNothing);
    }
    await close(tester);
  });

  testWidgets('a PDF opened partway down keeps the line through a length change', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfView(id: id, page: 3, down: 0.25, across: 0, zoom: 1), isTrue);
    await open(tester);
    final before = _card(id).pictureRect;
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester);
    final after = _card(id).pictureRect;
    expect(after.top, closeTo(before.top - 3.25 * (12 + 516 * 600 / 440), 0.01));
    expect(find.byKey(ValueKey('pdf-side-$id')), findsOneWidget);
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
    final title = find.byKey(ValueKey('embed-title-$id'));
    await tester.drag(title, const Offset(80, 25), kind: PointerDeviceKind.mouse);
    await wait(tester, 6);
    final moved = _card(id).pictureRect;
    expect(moved.left, closeTo(before.left + 80, 1));
    expect(moved.top, closeTo(before.top + 25, 1));
    expect(moved.size, before.size);
    final corner = find.byKey(ValueKey('pinned-resize-$id'));
    expect(tester.getBottomRight(corner).dy, closeTo(moved.top + (12 + 516 * 600 / 440) * 360 / 540, 1));
    await tester.drag(corner, const Offset(60, 80), kind: PointerDeviceKind.mouse);
    await wait(tester, 6);
    final resized = _card(id).pictureRect;
    expect(resized.width, greaterThan(moved.width));
    expect(resized.topLeft, moved.topLeft);
    expect(resized.height / resized.width, closeTo(moved.height / moved.width, 1e-9));
    await close(tester);
  });

  testWidgets('the switch works in Use and warns before undoing growth over another note', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.startText(x: 410, y: 1200), isTrue);
    expect(core.addText(text: 'Margin', color: 0xff000000, size: 20, wrap: 0, width: 100, height: 40), isNotNull);
    await open(tester);
    await _use(tester);
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 6);
    expect(_ring, findsNothing);
    expect(find.textContaining('Nothing was moved.'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await wait(tester, 6);
    expect(_card(id).fullLength, isFalse);
    expect(find.text('Use'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a zoomed window restores its reading place before and after moving along the column', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfView(id: id, page: 3, down: 0.25, across: 0.25, zoom: 2), isTrue);
    await open(tester);
    final before = _card(id).pictureRect;
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 5);
    expect(_card(id).pictureRect.top, closeTo(before.top - 3.25 * (12 + 516 * 600 / 440) + before.height * 0.2, 0.01));
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 5);
    final saved = core.pdfEmbed(id: id)!;
    expect((saved.page, saved.down, saved.across, saved.zoom), (3, 0.25, 0.25, 2));
    await tester.tap(find.byTooltip('Show full length'));
    await wait(tester, 5);
    final pan = await tester.startGesture(const Offset(900, 400), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await pan.moveBy(const Offset(0, -1440));
    await pan.up();
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 5);
    expect(core.pdfEmbed(id: id)!.page, 5);
    expect(_card(id).pictureRect.size, before.size);
    await close(tester);
  });

  testWidgets('page canvases and floating PDFs have no length switch', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    add();
    await open(tester);
    expect(find.text('Use'), findsOneWidget);
    expect(find.byTooltip('Show full length'), findsNothing);
    await close(tester);
  });

  testWidgets('the side field, search and return buttons keep the column out of Use', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.setPdfLength(id: id, height: 8600), isTrue);
    core.pan(dx: 0, dy: -1420);
    await open(tester);
    await tester.tap(find.byTooltip('Go to page'));
    await wait(tester, 3);
    expect(find.byKey(const ValueKey('pdf-page-field')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 5);
    expect(find.byKey(const ValueKey('pdf-search-field')), findsOneWidget);
    expect(_ring, findsNothing);
    await tester.tap(find.byTooltip('Back to window'));
    await wait(tester, 6);
    expect(find.text('Use'), findsOneWidget);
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

  testWidgets('search brings an offscreen PDF back at the same zoom and records the view', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    final zoom = core.zoomReadout();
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
    await tester.tap(find.byTooltip('Next match'));
    await wait(tester, 10);
    expect(_card(id).pictureRect.left, closeTo(8, 1));
    expect(core.zoomReadout(), zoom);
    expect(core.viewBack(), isTrue);
    expect(core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).pinned, isEmpty);
    await close(tester);
  });


  testWidgets('a pinned PDF scrolls in place, and its picture shows the pages where they were left', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final place = _card(id).pictureRect;
    final inner = Rect.fromLTRB(place.left + 20, place.top + 20, place.right - 60, place.bottom - 60);
    final first = await _pixels(tester, inner);
    await _use(tester);
    expect(_difference(first, await _pixels(tester, inner)), lessThan(2), reason: 'the picture showed the same page');
    expect(find.text('Done'), findsOneWidget);
    expect(tester.getRect(find.byType(PdfPagesView)), rectMoreOrLessEquals(place, epsilon: 1));
    final view = core.zoomReadout();
    await wheel(tester, place.center, 690);
    expect(find.text('Page 4'), findsOneWidget);
    expect(core.zoomReadout(), view);
    expect(_card(id).pictureRect, place, reason: 'the canvas stays still');
    final used = await _pixels(tester, inner);
    await tester.tap(find.text('Done'));
    await tester.pump();
    while (find.text('Done').evaluate().isNotEmpty) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump();
    }
    expect(_difference(await _pixels(tester, inner), used), lessThan(5), reason: 'the new picture is there at once');
    await wait(tester);
    expect(find.byType(PdfPagesView), findsNothing);
    expect(find.text('Page 4'), findsOneWidget);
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
    expect(find.text('Page 4'), findsOneWidget);
    await _use(tester);
    expect(find.text('Page 4'), findsOneWidget);
    await close(tester);
  });

  testWidgets('text in a pinned PDF is selected and highlighted at any zoom, with the buttons beside it', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], pdfTool: PdfTool.canvas);
    await _use(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await wait(tester, 3);
    expect(find.text('Done'), findsOneWidget, reason: 'choosing a tool keeps the PDF in use');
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
    expect(await lineAt(1.4), closeTo(line * 1.4, .5), reason: 'the buttons sit on the chosen line');
    final page = _card(id).pictureRect;
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester);
    expect(find.text('Done'), findsOneWidget);
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), contains(PdfTextMark));
    expect(core.canUndo(), isTrue);
    await close(tester);
  });

  testWidgets('Escape lets go of the text first and then gives the keyboard back; only Done ends the use', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final page = _card(id).pictureRect;
    await _use(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 5);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    expect(_ring, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    expect(_ring, findsNothing);
    expect(find.text('Done'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await wait(tester);
    expect(find.text('Use'), findsOneWidget);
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
      await _use(tester);
      await tester.tap(find.byTooltip('Contents and marks'));
      await wheel(tester, page.center * scale, 690);
      expect(find.text('Page 4'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await wait(tester, 3);
      final outside = page.centerLeft - const Offset(150, 0);
      await stroke(outside, const Offset(60, 30));
      expect(strokes(), 1, reason: 'the first stroke outside is drawn at once');
      expect(_ring, findsNothing);
      await stroke(outside, page.centerRight + const Offset(60, 0) - outside);
      expect(strokes(), 2, reason: 'a stroke that crosses the PDF stays on the canvas');
      expect(await marksIn(tester, 3), isEmpty);
      core.pan(dx: 3000, dy: 0);
      await wait(tester, 3);
      core.pan(dx: -3000, dy: 0);
      core.zoomAt(x: 0, y: 0, factor: 1.2);
      await wait(tester, 3);
      core.zoomAt(x: 0, y: 0, factor: 1 / 1.2);
      await undo(tester);
      await undo(tester, redo: true);
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Page 4'), findsOneWidget);
      expect(find.byType(PdfPanel), findsOneWidget);
      await stroke(page.center + const Offset(60, 0), const Offset(80, 40));
      await wait(tester, 100);
      expect(strokes(), 2, reason: 'a press inside goes to the PDF without Use');
      expect(_ring, findsOneWidget);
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
    await _use(tester);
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
    expect(find.text('Done'), findsOneWidget);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('two PDFs are in use together, each with its picked text and its open note', (tester) async {
    final first = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: first, shown: [140, 130, 420, 430]), isTrue);
    final second = add(link: 'outline.pdf', pages: [(0, 5)]);
    expect(core.pinEmbed(id: second, shown: [620, 130, 420, 430]), isTrue);
    await open(tester);
    await tester.tap(find.text('Use').first);
    await wait(tester);
    await tester.tap(find.text('Use'));
    await wait(tester);
    expect(find.text('Done'), findsNWidgets(2));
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
    expect(find.text('Done'), findsNWidgets(3), reason: 'both bars and the note');
    await tester.tap(find.descendant(of: find.byKey(ValueKey('pinned-bar-$first')), matching: find.text('Done')));
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).whereType<PdfNoteMark>().single.text, 'half a thought');
    expect(note, findsNothing);
    expect(find.text('Done'), findsOneWidget);
    await close(tester);
  });

  testWidgets('leaving the canvas writes the marks and the open note of a PDF in use', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)], onBack: () {}, pdfTool: PdfTool.canvas);
    await _use(tester);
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

  testWidgets('Done with text still selected takes its buttons away too', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    await _use(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, _card(id).pictureRect);
    expect(find.byKey(const ValueKey('pdf-popup')), findsOneWidget);
    await tester.tap(find.text('Done'));
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    expect(find.text('Use'), findsOneWidget);
    await close(tester);
  });

  testWidgets('at rest the pen draws ink on the canvas over a pinned PDF', (tester) async {
    final id = await _pinned(tester, link: 'reading.pdf', pages: [(2, 7)]);
    final original = file().readAsBytesSync();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await wait(tester, 3);
    await tester.dragFrom(_card(id).pictureRect.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester, 60);
    expect(find.text('Use'), findsOneWidget);
    expect(file().readAsBytesSync(), original);
    expect(core.canUndo(), isTrue);
    expect(core.pdfMarks(id: id), isEmpty);
    await close(tester);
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
    expect(find.text('Use'), findsOneWidget, reason: 'scaling needs no live pages');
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
    expect(find.text('Done'), findsOneWidget);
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
    testWidgets('a PDF at rest scrolls under the wheel and the touchpad without being used, at a UI scale of $scale', (tester) async {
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
      expect(await _pixels(tester, inner), first, reason: 'the picture stays until the pages are drawn');
      await pumpWork(tester, () => find.text('Page 4').evaluate().isNotEmpty);
      expect((core.zoomReadout(), core.canUndo()), state);
      expect(_card(id, uiScale: scale).pictureRect, card, reason: 'the canvas stays still');
      expect(find.text('Use'), findsOneWidget);
      expect(_ring, findsNothing);
      expect(FocusManager.instance.primaryFocus, focus);
      final scrolled = await _pixels(tester, inner);
      expect(_difference(scrolled, first), greaterThan(5));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.dragFrom(place.center, const Offset(80, 40), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(core.debugSessionStats().strokeCount.toInt(), 1, reason: 'the pen still draws on the canvas');
      core.undo();
      await pumpWork(tester, () => find.byType(PdfPagesView).evaluate().isEmpty);
      final saved = core.pdfEmbed(id: id)!;
      expect((saved.page, saved.down > 0), (2, true));
      expect(find.text('Page 4'), findsOneWidget);
      final rested = await _pixels(tester, inner);
      expect(_difference(rested, scrolled), lessThan(_difference(rested, first) / 2), reason: 'the new picture is there at once');

      final pad = TestPointer(7, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(place.center));
      await tester.sendEventToBinding(pad.panZoomUpdate(place.center, pan: Offset(0, 1500 * scale)));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await pumpWork(tester, () => core.pdfEmbed(id: id)!.down == 0);
      await tester.tap(find.text('Use'));
      await wait(tester);
      expect(find.text('Done'), findsOneWidget);
      await wait(tester, 150);
      expect(find.text('Done'), findsOneWidget, reason: 'the end of the scroll takes nothing out of use');
      await close(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('a pinned PDF that cannot be shown leaves the wheel to the canvas', (tester) async {
    final id = await _pinned(tester, link: 'gone.pdf');
    final place = _card(id).pictureRect;
    await wheel(tester, place.center, 40);
    expect(_card(id).pictureRect.width, lessThan(place.width));
    await close(tester);
  });

  testWidgets('two fingers on a touchpad scroll a PDF in use', (tester) async {
    final id = await _pinned(tester);
    await _use(tester);
    final place = _card(id).pictureRect;
    final pad = TestPointer(7, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(place.center));
    await tester.sendEventToBinding(pad.panZoomUpdate(place.center, pan: const Offset(0, -900)));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await wait(tester);
    expect(find.text('Page 4'), findsOneWidget);
    expect(_card(id).pictureRect, place);
    await close(tester);
  });

  testWidgets('Contents and Search on the resting bar first put the PDF in use', (tester) async {
    await _pinned(tester);
    await tester.tap(find.byTooltip('Search'));
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-search-field')), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
    await close(tester);
  });
}
