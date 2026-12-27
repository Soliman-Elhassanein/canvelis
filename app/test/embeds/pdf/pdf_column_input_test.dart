import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pdf_search_bar.dart';
import 'package:canvelis/embeds/pdf_speaker.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_scene.dart';
import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/pump.dart' show tapDockTool;

const stride = 516 * 842 / 595 + 12;

int column({int count = 4, double scale = 1}) {
  File('${folder.path}/PDFs/book.pdf').writeAsBytesSync(heavyPdfBytes(count));
  final id = add(link: 'book.pdf', pages: [(0, count)]);
  expect(core.pinEmbed(id: id, shown: [300, 80, 540 * scale, 500 * scale], width: 540), isTrue);
  expect(core.setPdfLength(id: id, height: 12 + stride * count), isTrue);
  core.keepPdfMarksInCanvas(id: id, stay: true);
  return id;
}

PdfReading reading(WidgetTester tester, int id) =>
    tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.readingOf(id)!;

Future<void> select(WidgetTester tester) async {
  await open(tester);
  await tester.tap(find.byTooltip('Select'));
  await tester.pump();
}

void main() {
  setUpPdfWindows();

  for (final start in [0, 10]) {
    testWidgets('500 pages from bar on page ${start + 1} navigate and return to the reading place', (tester) async {
      File('${folder.path}/PDFs/book.pdf').writeAsBytesSync(heavyPdfBytes(500, chapter: 249));
      final id = add(link: 'book.pdf', pages: [(0, 500)]);
      expect(core.pinEmbed(id: id, shown: [300, 100, 540, 500]), isTrue);
      core.keepPdfMarksInCanvas(id: id, stay: true);
      core.changePdfMarks(id: id, remove: [], add: [
        core.PdfMarkData(page: start, kind: core.PdfMarkKind.note, places: Float32List.fromList([.12, .4]),
            color: 0xffffdd00, width: 0, text: 'Keep'),
        core.PdfMarkData(page: start, kind: core.PdfMarkKind.highlight, places: Float32List.fromList([.1, .2, .6, .25]),
            color: 0xffffdd00, width: 0, text: 'words'),
      ]);
      await open(tester);
      await tester.tap(find.byTooltip('Hand'));
      await wait(tester, 3);
      await revealControl(tester, find.byTooltip('Show full length'));
      await tester.tap(find.byTooltip('Show full length'));
      await wait(tester);
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final r = reading(tester, id);
      if (start > 0) await wheel(tester, const Offset(500, 450), start * stride);
      final bar = pillOf(id);
      final first = r.scroll!.spot(start).top;
      final y = start == 0 ? null : tester.getTopLeft(bar).dy;

      Future<void> back() async {
        await wait(tester, 6);
        expect(r.page, 249);
        expect(pdfs.inUse(id), isFalse);
        if (y != null) expect(tester.getTopLeft(bar).dy, y);
        expect(core.viewBack(), isTrue);
        pdfs.frames.changed(FrameReason.view);
        await wait(tester, 8);
        expect(r.scroll!.spot(start).top, closeTo(first, .01));
        expect(bar, findsOneWidget);
      }

      await revealControl(tester, find.byTooltip('Go to page'));
      await tester.tap(find.byTooltip('Go to page'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '250');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await back();
      await revealControl(tester, find.byTooltip('Contents and marks'));
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      await tester.tap(find.text('Chapter'));
      await back();
      final hit = r.visibleLinks.firstWhere((hit) => (Offset.zero & r.columnView!.size).contains(hit.rect.center));
      await click(tester, r.columnView!.topLeft + hit.rect.center);
      await back();
      final left = r.columnView!.left;
      await tester.dragFrom(const Offset(490, 410), const Offset(40, 0), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      expect(r.columnView!.left, greaterThan(left));
      await tester.tap(find.byTooltip('Select'));
      await wait(tester, 3);
      final spot = r.scroll!.spot(start);
      Offset at(double x, double y) => r.columnView!.topLeft + Offset(spot.left + spot.width * x, spot.top + spot.height * y);
      await tester.dragFrom(at(.12, .4) + const Offset(4, 4), Offset(spot.width * .1, 0), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      expect(core.pdfMarks(id: id).singleWhere((m) => m.kind == core.PdfMarkKind.note).places.first, closeTo(.22, .001));
      await click(tester, at(.2, .22));
      await tester.tap(find.byTooltip('Underline'));
      await wait(tester, 4);
      expect(core.pdfMarks(id: id).any((m) => m.kind == core.PdfMarkKind.underline), isTrue);
      await revealControl(tester, find.byTooltip('Search'));
      await tester.tap(find.byTooltip('Search'));
      await wait(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'Page ');
      await pumpWork(tester, () => (r.finder?.matches.length ?? 0) > start + 1);
      await wait(tester, 3);
      expect(r.page, start);
      await tester.tap(find.byTooltip('Next match'));
      await wait(tester, 6);
      expect(r.page, start + 1);
      if (y != null) expect(tester.getTopLeft(bar).dy, y);
      expect(pdfs.inUse(id), isFalse);
      await tester.tap(find.byTooltip('Close search'));
      await wait(tester, 3);
      await revealControl(tester, find.byTooltip('Back to window'));
      await tester.tap(find.byTooltip('Back to window'));
      await wait(tester, 8);
      expect(core.pdfEmbed(id: id)!.page, start + 1);
      await close(tester);
    });
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('player, search and side bar stay apart at $width', (tester) async {
      const channel = MethodChannel('canvelis/speech');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final size = Size(width, 800);
      final w = width < 600 ? width - 16 : 540.0;
      core.frame(width: width, height: 800, frameIntervalUs: BigInt.zero);
      File('${folder.path}/PDFs/book.pdf').writeAsBytesSync(heavyPdfBytes(500));
      final id = add(link: 'book.pdf', pages: [(0, 500)]);
      expect(core.pinEmbed(id: id, shown: [(width - w) / 2, 100, w, 500], width: 540), isTrue);
      expect(core.setPdfLength(id: id, height: 12 + stride * 500), isTrue);
      core.pan(dx: 0, dy: -stride * 249 * w / 540);
      await open(tester, size: size);
      await tapDockTool(tester, 'Select');
      await wait(tester, 3);
      final r = reading(tester, id);
      final spot = r.scroll!.spot(249);
      final at = r.columnView!.topLeft + Offset(spot.left + spot.width * .2, spot.top + spot.height * .23);
      await tester.dragFrom(at, Offset(spot.width * .5, 40), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      await tester.tap(find.byTooltip('Read from here'));
      await wait(tester, 4);
      await revealControl(tester, find.byTooltip('Search'));
      await tester.tap(find.byTooltip('Search'));
      await wait(tester, 4);
      final side = tester.getRect(faceOf(id));
      final player = tester.getRect(find.byType(PdfPlayer));
      final search = tester.getRect(find.byType(PdfSearchBar));
      expect(player.overlaps(side) || search.overlaps(side) || player.overlaps(search), isFalse);
      await close(tester);
    });
  }

  testWidgets('wheel reads the column, Ctrl zooms at the pointer and the window stays put', (tester) async {
    final id = column();
    await open(tester);
    final r = reading(tester, id);
    const at = Offset(450, 400);
    final top = r.scroll!.spot(0).top;
    final zoom = core.zoomReadout();
    await wheel(tester, at, 380);
    expect(core.zoomReadout(), zoom);
    expect(r.scroll!.spot(0).top, lessThan(top));
    final before = r.placeAt(at - const Offset(300, 0))!;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await wheel(tester, at, -120);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(core.zoomReadout(), isNot(zoom));
    expect(r.placeAt(at - r.columnView!.topLeft)!.x, closeTo(before.x, .001));
    expect(core.pdfEmbed(id: id)!.down, 0);
    await close(tester);
  });

  testWidgets('Select extends across pages and keeps moving at the screen edge', (tester) async {
    final id = column(scale: .6);
    await select(tester);
    final r = reading(tester, id);
    final drag = await tester.startGesture(const Offset(350, 150), kind: PointerDeviceKind.mouse);
    await drag.moveTo(const Offset(560, 720));
    await wait(tester, 6);
    expect(r.picker.spans.keys, [0, 1]);
    final top = r.scroll!.spot(0).top;
    await drag.moveTo(const Offset(550, 820));
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    expect(r.scroll!.spot(0).top, lessThan(top));
    await drag.up();
    await wait(tester, 5);
    expect(find.byKey(const ValueKey('pdf-popup')), findsOneWidget);
    await close(tester);
  });

  testWidgets('a highlight changes and undo restores it', (tester) async {
    final id = column();
    core.changePdfMarks(id: id, remove: [], add: [
      core.PdfMarkData(page: 0, kind: core.PdfMarkKind.highlight, places: Float32List.fromList([.1, .2, .6, .25]),
          color: 0xffffdd00, width: 0, text: 'words'),
    ]);
    await select(tester);
    await click(tester, const Offset(480, 300));
    await tester.tap(find.byTooltip('Underline'));
    await tester.pump();
    expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.underline);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.highlight);
    await close(tester);
  });

  testWidgets('a note on page 400 follows Select at two scales', (tester) async {
    final id = column(count: 500);
    core.changePdfMarks(id: id, remove: [], add: [
      core.PdfMarkData(page: 399, kind: core.PdfMarkKind.note, places: Float32List.fromList([.25, .3]),
          color: 0xffffdd00, width: 0, text: 'Keep'),
    ]);
    core.pan(dx: 0, dy: -stride * 399);
    await select(tester);
    final r = reading(tester, id);
    for (final x in [.25, .35]) {
      final spot = r.scroll!.spot(399);
      final at = r.columnView!.topLeft + Offset(spot.left + spot.width * x + 4, spot.top + spot.height * .3 + 4);
      await tester.dragFrom(at, Offset(spot.width * .1, 0), kind: PointerDeviceKind.mouse);
      await wait(tester, 5);
      final note = core.pdfMarks(id: id).single;
      expect(note.page, 399);
      expect(note.places.first, closeTo(x + .1, .001));
      if (x == .25) {
        core.zoomAt(x: at.dx, y: at.dy, factor: 1.5);
        tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.frames.changed(FrameReason.view);
        await wait(tester);
      }
    }
    await close(tester);
  });

  testWidgets('an image above the column gets the press', (tester) async {
    final id = column();
    final bytes = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    final ticket = core.beginAddImages(at: (480, 300));
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket)));
    core.addImages(ticket: ticket, items: [intake!.item!]);
    await select(tester);
    await click(tester, const Offset(480, 300));
    expect(core.selectionCount(), 1);
    expect(reading(tester, id).picker.isEmpty, isTrue);
    await close(tester);
  });

  testWidgets('only ink above a column takes Select', (tester) async {
    void ink(double y) {
      core.setTool(tool: core.Tool.draw);
      core.pointerDown(id: BigInt.one, x: 460, y: y, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 510, y: y, tUs: BigInt.from(5000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(10000));
      core.finishStroke();
    }
    ink(350);
    final id = column();
    core.reorderEmbed(id: id, step: core.LayerStep.top);
    ink(400);
    expect(core.inkAboveEmbed(x: 480, y: 350), isFalse);
    expect(core.inkAboveEmbed(x: 480, y: 400), isTrue);
    await select(tester);
    await click(tester, const Offset(480, 350));
    expect(core.selectionCount(), 0);
    await click(tester, const Offset(480, 400));
    expect(core.selectionCount(), 1);
    await close(tester);
  });

  testWidgets('Ctrl+F zooms to a distant match and Previous view returns', (tester) async {
    final id = column(count: 40, scale: .4);
    await open(tester);
    final r = reading(tester, id);
    final zoom = core.zoomReadout();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(const Offset(395, 240));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 5);
    await mouse.removePointer();
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'Page 40');
    await wait(tester, 40);
    expect(r.page, 39);
    expect(core.zoomReadout(), isNot(zoom));
    expect(core.pdfEmbed(id: id)!.page, 0);
    expect(core.viewBack(), isTrue);
    expect(core.zoomReadout(), zoom);
    await close(tester);
  });

  testWidgets('the same match stays still and search closes when the column leaves the screen', (tester) async {
    final id = column();
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final r = pdfs.readingOf(id)!;
    final before = r.columnView;
    r.find();
    await wait(tester, 4);
    r.finder!.type('Page 1');
    await wait(tester, 25);
    expect(r.finder!.current, 0);
    expect(r.columnView, before);
    core.pan(dx: -1600, dy: 0);
    pdfs.frames.changed(FrameReason.view);
    await wait(tester, 4);
    expect(r.columnView, isNull);
    expect(r.finder, isNull);
    expect(find.byType(PdfSearchBar), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 3);
    expect(find.text('Search this canvas'), findsOneWidget);
    expect(r.columnView, isNull);
    await close(tester);
  });

  testWidgets('reading aloud follows the next page and stops on undo, removal and close', (tester) async {
    const channel = MethodChannel('canvelis/speech');
    final messenger = tester.binding.defaultBinaryMessenger;
    var utterance = 0;
    var stops = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'stop') {
        stops++;
        return null;
      }
      utterance = (call.arguments as Map)['id'] as int;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final id = column();
    core.changePdfMarks(id: id, remove: [], add: [
      core.PdfMarkData(page: 0, kind: core.PdfMarkKind.note, places: Float32List.fromList([.1, .1]),
          color: 0xffffdd00, width: 0, text: 'Undo'),
    ]);
    await select(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final r = pdfs.readingOf(id)!;
    Future<void> speak() async {
      await tester.dragFrom(const Offset(360, 270), const Offset(250, 48), kind: PointerDeviceKind.mouse);
      await wait(tester, 4);
      await tester.tap(find.byTooltip('Read from here'));
      await wait(tester, 4);
      expect(pdfs.speaker!.speaksIn(pdfs.readingOf(id)!), isTrue);
    }
    await speak();
    for (var part = 0; part < 40 && pdfs.speaker!.page == 0; part++) {
      await messenger.handlePlatformMessage(channel.name,
          channel.codec.encodeMethodCall(MethodCall('ended', [utterance, true])), (_) {});
      await tester.pump();
    }
    await wait(tester, 8);
    expect(r.page, 1);
    expect(find.byTooltip('Stop reading'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 4);
    expect(core.pdfMarks(id: id), isEmpty);
    expect(stops, 1);
    await speak();
    expect(core.deleteEmbed(id: id), isTrue);
    pdfs.frames.changed(FrameReason.image);
    await wait(tester, 4);
    expect(stops, 2);
    core.undo();
    pdfs.frames.changed(FrameReason.history);
    await wait(tester);
    await speak();
    await close(tester);
    expect(stops, greaterThan(2));
  });

  testWidgets('speech leaves the reader where they moved even when the spoken page changes', (tester) async {
    const channel = MethodChannel('canvelis/speech');
    final messenger = tester.binding.defaultBinaryMessenger;
    var utterance = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'speak') return null;
      utterance = (call.arguments as Map)['id'] as int;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final id = column();
    await select(tester);
    final r = reading(tester, id);
    await tester.dragFrom(const Offset(360, 270), const Offset(250, 48), kind: PointerDeviceKind.mouse);
    await wait(tester, 4);
    await tester.tap(find.byTooltip('Read from here'));
    await wait(tester, 4);
    await wheel(tester, const Offset(420, 360), 2300);
    await wait(tester, 5);
    expect(r.page, 3);
    final top = r.scroll!.spot(3).top;
    final speaker = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.speaker!;
    for (var part = 0; part < 40 && speaker.page == 0; part++) {
      await messenger.handlePlatformMessage(channel.name,
          channel.codec.encodeMethodCall(MethodCall('ended', [utterance, true])), (_) {});
      await tester.pump();
    }
    await wait(tester, 8);
    expect(speaker.page, 1);
    expect(r.scroll!.spot(3).top, top);
    await close(tester);
  });

  testWidgets('Hand, trackpad, touch and the wheel beside the book stay on the canvas', (tester) async {
    final id = column();
    await open(tester);
    await tester.tap(find.byTooltip('Hand'));
    await tester.pump();
    final r = reading(tester, id);
    const at = Offset(540, 460);
    final saved = core.pdfEmbed(id: id)!;
    final initial = r.columnView!.left;
    await tester.dragFrom(at, const Offset(60, 0), kind: PointerDeviceKind.mouse);
    await wait(tester, 5);
    expect(r.columnView!.left, greaterThan(initial));
    final before = r.columnView!.left;
    final pad = TestPointer(7, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(at));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(-70, 0)));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await wait(tester, 5);
    expect(r.columnView!.left, lessThan(before));
    final touch = r.columnView!.left;
    await tester.dragFrom(at, const Offset(120, 0));
    await wait(tester, 5);
    expect(r.columnView!.left, greaterThan(touch));
    final zoom = core.zoomReadout();
    await wheel(tester, const Offset(120, 500), 100);
    expect(core.zoomReadout(), isNot(zoom));
    expect(core.pdfEmbed(id: id)!.down, saved.down);
    expect(core.pdfEmbed(id: id)!.page, saved.page);
    await close(tester);
  });

  testWidgets('a page jump and Previous view preserve a nonzero window place without Use', (tester) async {
    final id = column();
    expect(core.setPdfView(id: id, page: 1, down: .3, across: .25, zoom: 2), isTrue);
    final saved = core.pdfEmbed(id: id)!;
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final r = pdfs.readingOf(id)!;
    pdfs.use(id);
    expect(pdfs.inUse(id), isFalse);
    final before = r.columnView;
    r.goTo(3);
    await wait(tester);
    expect(r.page, 3);
    expect(core.viewBack(), isTrue);
    pdfs.frames.changed(FrameReason.view);
    await wait(tester);
    expect(r.columnView, before);
    expect(r.page, 0);
    expect(core.setPdfLength(id: id), isTrue);
    pdfs.frames.changed(FrameReason.image);
    await wait(tester);
    final reopened = core.pdfEmbed(id: id)!;
    expect((reopened.page, reopened.down, reopened.across, reopened.zoom),
        (saved.page, saved.down, saved.across, saved.zoom));
    await close(tester);
  });

  testWidgets('Vello paints the search hit in the page layer', (tester) async {
    final id = column();
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final r = pdfs.readingOf(id)!;
    r.find();
    await wait(tester, 4);
    r.finder!.type('Page 1');
    await wait(tester, 25);
    expect(r.finder!.current, 0);
    final scene = VelloCanvas(desktop, 1, (_) => 1);
    pdfs.images.paintColumn!(scene, id, Rect.fromLTWH(300, 129, 540, 12 + stride * 4), desktop, 1);
    expect(scene.refused, isNull);
    await close(tester);
  });
}
