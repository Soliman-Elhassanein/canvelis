import 'dart:async';
import 'dart:ui' show AppExitResponse, PictureRecorder;
import 'dart:io';

import 'package:canvelis/screens/canvas_dock.dart';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/embeds/open_pdf.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/pdf_rasters.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pdf_window.dart';
import 'package:canvelis/embeds/pdf_search_bar.dart';
import 'package:canvelis/settings.dart' show DeviceSettings, PdfTool;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart' show pdfLineColor;
import 'package:flutter/foundation.dart' show Uint8List, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/text_boxes.dart' show loadTextFonts, keep, openCanvas;
import '../../support/pump.dart';

class _Marks extends Fake implements PdfMarkStore {
  @override
  List<PdfChange> canvasMarks() => [];
}

class _Memory extends PictureMemory {
  bool failNext = false;
  int failures = 0;

  @override
  bool room(int bytes, Kept rank) {
    if (failNext) {
      failNext = false;
      failures++;
      throw StateError('raster allocation failed');
    }
    return super.room(bytes, rank);
  }
}

double _zoom(WidgetTester tester, int id) => tester.getRect(window(id)).width / tester.getSize(find.byType(PdfWindow)).width;

Future<void> _pullLeft(WidgetTester tester, int id, {required double by}) async {
  final from = tester.getRect(window(id));
  await openPill(tester, id);
  final reach = (from.bottomLeft - from.topRight) * (by - 1);
  await tester.dragFrom(from.bottomLeft + const Offset(10, -10), reach, kind: PointerDeviceKind.mouse);
  await wait(tester, 3);
}

PdfReading _reader(OpenPdf pdf, double width, {double zoom = 1}) => PdfReading(
  pdf: pdf, parts: const [(first: 2, count: 1)], place: (page: 2, down: 0, across: 0, zoom: zoom),
  onSettled: (_) {}, onPick: () {}, find: () {}, marks: _Marks(),
)..show(Size(width, 400), 1);

Future<List<int>> _pixels(WidgetTester tester, PdfReading reading) async {
  final recorder = PictureRecorder();
  PdfPagesPainter(reading).paint(Canvas(recorder), Size(reading.width, 400));
  final picture = recorder.endRecording();
  return (await tester.runAsync(() async {
    final image = await picture.toImage(reading.width.round(), 400);
    final data = await image.toByteData();
    image.dispose();
    picture.dispose();
    return data!.buffer.asUint8List();
  }))!;
}

void main() {
  setUpPdfWindows();

  for (final ordered in [true, false]) {
    testWidgets('a retired provider response cannot close a newer reader of the same URI (ordered $ordered)', (tester) async {
      const uri = 'content://provider/document/current.pdf';
      const channel = MethodChannel('canvelis/storage');
      final first = Completer<String>();
      final pending = Completer<void>();
      final closed = <String>[];
      final old = file('outline').path;
      final current = file().path;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'closePdf') {
          closed.add(call.arguments as String);
          return null;
        }
        if (pending.isCompleted) return current;
        pending.complete();
        return first.future;
      });
      final shelf = PdfShelf(WorkOrder(), opened: (_) {}, saveFailed: (_, error) => fail('$error'));
      final retired = shelf.take(uri);
      await pending.future;
      shelf.retire((_, _) {});
      if (ordered) {
        first.complete(old);
        await tester.pump();
      }
      final active = shelf.take(uri);
      await wait(tester);
      expect(active.contents!.book.pageCount, 12);
      if (!ordered) first.complete(old);
      await wait(tester);
      expect(retired.closed, isTrue);
      expect(closed, [old]);
      unawaited(active.wantMarks([2]));
      await pumpWork(tester, () => active.marks.containsKey(2));
      shelf.dispose();
      await wait(tester);
      expect(closed, [old, current]);
    });
  }

  testWidgets('a released raster finishing after overlay retirement cannot become an unmarked fallback', (tester) async {
    final shelf = PdfShelf(WorkOrder(), opened: (_) {}, saveFailed: (_, error) => fail('$error'));
    final pdf = shelf.take(file().path);
    await pumpWork(tester, () => pdf.rasters != null);
    final pending = Completer<Uint8List>();
    pdf.rasters!.dispose();
    final pages = pdf.rasters = PdfRasters((area, {wanted}) => pending.future, pdf.contents!.sizes,
        shelf.work, memory: shelf.memory);
    final key = pages.wholeKey(2, 258);
    final area = pages.areaOf(key);
    pages.want(1, [key]);
    pages.release(1);
    pdf.change(const [AddPdfMark(2, PdfTextMark(id: 'canvelis-released', color: 0xffc98a42,
        kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .1, right: .6, bottom: .25)]))]);
    expect(pdf.undrawn, hasLength(1));
    await pumpWork(tester, () => pdf.undrawn.isEmpty);
    expect(pages.whole(2, 516), isNull);
    expect(pages.bytes, greaterThan(0));
    pending.complete(Uint8List(area.width * area.height * 4));
    await pumpWork(tester, () => pages.bytes == 0 || pages.tile(key) != null);
    expect(pages.whole(2, 516), isNull);
    expect(pages.bytes, 0);
    shelf.dispose();
    await wait(tester, 3);
  });

  testWidgets('a change to two pages retries the visible second page at its new version', (tester) async {
    final memory = _Memory();
    final shelf = PdfShelf(WorkOrder(), memory: memory, opened: (_) {}, saveFailed: (_, error) => fail('$error'));
    final pdf = shelf.take(file().path);
    await pumpWork(tester, () => pdf.rasters != null);
    final pages = pdf.rasters!;
    final key = pages.wholeKey(2, 516);
    memory.failNext = true;
    final reading = _reader(pdf, 540);
    await pumpWork(tester, () => memory.failures == 1 && pdf.marks[2] != null);
    expect(pages.tile(key), isNull);
    void refuseReplacement() {
      if (pages.tile(key) != null) memory.failNext = true;
    }
    pages.addListener(refuseReplacement);
    pdf.change(const [
      AddPdfMark(1, PdfTextMark(id: 'canvelis-offscreen', color: 0xffc98a42,
          kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .1, right: .6, bottom: .25)])),
      AddPdfMark(2, PdfTextMark(id: 'canvelis-visible', color: 0xffc98a42,
          kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .1, right: .6, bottom: .25)])),
    ]);
    await pumpWork(tester, () => pages.tile(key) != null);
    pages.removeListener(refuseReplacement);
    memory.failNext = false;
    final first = await _pixels(tester, reading);
    final version = pages.versionOf(pages.tile(key));
    pages.redraw(2);
    await pumpWork(tester, () => pages.upToDate(2));
    expect(await _pixels(tester, reading), orderedEquals(first));
    expect(version, 1);
    expect(memory.failures, 1);
    expect(pdf.undrawn, isEmpty);
    reading.dispose();
    shelf.dispose();
    await wait(tester, 3);
  });

  testWidgets('a width queued after a change paints the first native result once and retires on eviction', (tester) async {
    final memory = _Memory();
    final shelf = PdfShelf(WorkOrder(), memory: memory, opened: (_) {}, saveFailed: (_, error) => fail('$error'));
    final pdf = shelf.take(file().path);
    await pumpWork(tester, () => pdf.rasters != null);
    final pages = pdf.rasters!;
    final old = _reader(pdf, 270);
    final a = pages.wholeKey(2, 258);
    final b = pages.wholeKey(2, 516);
    await pumpWork(tester, () => pages.tile(a) != null && pdf.marks[2] != null);
    old.dispose();
    pdf.change(const [AddPdfMark(2, PdfTextMark(id: 'canvelis-queued', color: 0xffc98a42,
        kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .1, right: .6, bottom: .25)]))]);
    final next = _reader(pdf, 540);
    void refuseReplacement() {
      if (pages.tile(b) != null) memory.failNext = true;
    }
    pages.addListener(refuseReplacement);
    await pumpWork(tester, () => pages.tile(b) != null);
    pages.removeListener(refuseReplacement);
    memory.failNext = false;
    final first = await _pixels(tester, next);
    expect(memory.failures, 0);
    expect(pages.versionOf(pages.tile(b)), pages.pageVersion(2));
    expect(pdf.undrawn, hasLength(1));
    final current = pages.tile(b);
    pages.letGo(Kept.spare, pages.bytes);
    await tester.pump();
    expect(pages.tile(a), isNull);
    expect(pages.tile(b), same(current));
    expect(pdf.undrawn, isEmpty);
    pages.redraw(2);
    await pumpWork(tester, () => pages.upToDate(2));
    expect(await _pixels(tester, next), orderedEquals(first));
    next.dispose();
    shelf.dispose();
    await wait(tester, 3);
  });

  testWidgets('adjacent stale and fresh PDF tiles each paint the highlight once', (tester) async {
    final memory = _Memory();
    final shelf = PdfShelf(WorkOrder(), memory: memory, opened: (_) {}, saveFailed: (_, error) => fail('$error'));
    final pdf = shelf.take(file().path);
    await pumpWork(tester, () => pdf.rasters != null);
    final pages = pdf.rasters!;
    final reading = _reader(pdf, 1350, zoom: 2.5);
    final spot = reading.spotOf(0)!;
    final tiles = tilesOf(reading.scroll!, spot, pages, 1);
    expect(tiles, hasLength(2));
    final whole = pages.wholeKey(2, spot.width.round());
    await pumpWork(tester, () => pages.upToDate(2) && pdf.marks[2] != null);
    pages.want(reading, [tiles.first, whole, tiles.last]);
    final blank = await _pixels(tester, reading);
    memory.failNext = true;
    pdf.change(const [AddPdfMark(2, PdfTextMark(id: 'canvelis-tiles', color: 0xffc98a42,
        kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .01, right: .5, bottom: .06)]))]);
    final pending = await _pixels(tester, reading);
    await pumpWork(tester, () => pages.versionOf(pages.tile(tiles.last)) == 1);
    expect(memory.failures, 1);
    expect(pages.versionOf(pages.tile(tiles.first)), 0);
    final mixed = await _pixels(tester, reading);
    pages.redraw(2);
    await pumpWork(tester, () => pages.upToDate(2));
    final settled = await _pixels(tester, reading);
    List<int> strip(List<int> pixels, int x) => [
      for (var y = 150; y < 260; y++) ...pixels.getRange((y * 1350 + x) * 4, (y * 1350 + x + 100) * 4),
    ];
    for (final x in [800, 1150]) {
      final expected = strip(x == 800 ? pending : settled, x);
      expect(listEquals(strip(blank, x), expected), isFalse);
      expect(strip(mixed, x), orderedEquals(expected));
    }
    reading.dispose();
    shelf.dispose();
    await wait(tester, 3);
  });

  testWidgets('shared widths paint a highlight once while one redraw fails twice', (tester) async {
    final memory = _Memory();
    final shelf = PdfShelf(WorkOrder(), memory: memory, opened: (_) {}, saveFailed: (_, error) => fail('$error'));
    final pdf = shelf.take(file().path);
    await pumpWork(tester, () => pdf.rasters != null);
    final pages = pdf.rasters!;
    final small = _reader(pdf, 270);
    final large = _reader(pdf, 540);
    final a = pages.wholeKey(2, 258);
    final b = pages.wholeKey(2, 516);
    await pumpWork(tester, () => pages.tile(a) != null && pages.tile(b) != null && pdf.marks[2] != null);
    final oldA = pages.tile(a);
    final oldB = pages.tile(b);
    final blank = await _pixels(tester, small);
    final blankLarge = await _pixels(tester, large);
    memory.failNext = true;
    pdf.change(const [AddPdfMark(2, PdfTextMark(id: 'canvelis-shared', color: 0xffc98a42,
        kind: PdfTextMarkKind.highlight, lines: [(left: .1, top: .1, right: .6, bottom: .25)]))]);
    final pending = await _pixels(tester, small);
    expect(listEquals(blank, pending), isFalse);
    await pumpWork(tester, () => pages.tile(b) != oldB);
    expect(memory.failures, 1);
    memory.failNext = true;
    pages.want(small, [a]);
    await wait(tester, 2);
    expect(memory.failures, 2);
    expect(pages.tile(a), same(oldA));
    expect(await _pixels(tester, small), orderedEquals(pending));
    final partial = await _pixels(tester, large);
    expect(listEquals(blankLarge, partial), isFalse);
    pages.redraw(2);
    await pumpWork(tester, () => pages.upToDate(2));
    expect(await _pixels(tester, large), orderedEquals(partial));
    expect(pdf.undrawn, isEmpty);
    small.dispose();
    large.dispose();
    shelf.dispose();
    await wait(tester, 3);
  });

  for (final width in [375, 820, 1280]) {
    testWidgets('Floating PDF allows app exit at $width', (tester) async {
      await tester.runAsync(loadTextFonts);
      add(link: 'reading.pdf', pages: [(2, 7)]);
      final size = Size(width.toDouble(), 800);
      await openCanvas(tester, blank: false, size: size, dark: width == 820,
          settings: DeviceSettings(canvasFolder: folder.path, floatingPaletteVisible: false));
      await wait(tester, 6);
      final exit = tester.binding.handleRequestAppExit();
      await wait(tester, 5);
      expect(await exit, AppExitResponse.exit);
      await close(tester);
    });
  }

  testWidgets('PDF drags keep native canvas ink off through lift and cancel', (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (call) async {
      if (call.method == 'setEnabled' || call.method == 'clear') calls.add(call.method);
      return null;
    });
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester, inkLayer: true);
    expect(calls, isEmpty);
    final undo = core.canUndo();
    final page = tester.getRect(find.byType(PdfPagesView));
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
      final drag = await tester.startGesture(page.center, kind: kind);
      await drag.moveBy(const Offset(0, -60));
      if (kind == PointerDeviceKind.touch) {
        await drag.up();
      } else {
        await drag.cancel();
      }
      await tester.pump();
      expect(calls, isEmpty, reason: kind.name);
      expect(core.canUndo(), undo, reason: kind.name);
    }
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('a window scrolls its own pages, says the real page number and reopens there', (tester) async {
    final id = add();
    await open(tester);
    await openSettings(tester, id);
    expect(find.descendant(of: find.byKey(const ValueKey('pdf-page')), matching: find.text('3')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settlePill(tester);
    final view = core.zoomReadout();
    final undo = core.canUndo();
    await wheel(tester, tester.getCenter(window(id)), 900);
    await openSettings(tester, id);
    expect(find.descendant(of: find.byKey(const ValueKey('pdf-page')), matching: find.text('4')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settlePill(tester);
    expect(core.zoomReadout(), view);
    expect(core.canUndo(), undo);
    final read = core.pdfEmbed(id: id)!;
    expect(read.page, 3);
    await close(tester);
    await open(tester);
    await openSettings(tester, id);
    expect(find.descendant(of: find.byKey(const ValueKey('pdf-page')), matching: find.text('4')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settlePill(tester);
    await close(tester);
  });

  testWidgets('the selection bar goes below text near the PDF title bar', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final pages = find.byType(PdfPagesView);
    final page = tester.getRect(pages);
    await wheel(tester, page.center, 45);
    await tester.dragFrom(page.topLeft + const Offset(60, 12), const Offset(115, 60), kind: PointerDeviceKind.mouse);
    await wait(tester);
    final line = tester.widget<PdfPagesView>(pages).reading.pickedRect!;
    final bar = tester.getRect(find.byKey(const ValueKey('pdf-popup')));
    expect(bar.top, closeTo(page.top + line.bottom + 8, .5));
    await close(tester);
  });

  testWidgets('select drags over words, copies them and lets go on Escape and on the next press', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final copied = <String>[];
    final offered = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      })
      ..setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'), (call) async {
        if (call.method == 'selectText') offered.add(call.arguments as String);
        return null;
      });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'), null));
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await wait(tester, 3);
    final page = tester.getRect(find.byType(PdfPagesView));
    final popup = find.byKey(const ValueKey('pdf-popup'));

    await tester.dragFrom(page.topLeft + const Offset(60, 40), const Offset(300, 60), kind: PointerDeviceKind.mouse);
    await wait(tester);
    expect(popup, findsOneWidget);
    expect(find.byTooltip('Speak aloud'), findsNothing);
    await tester.tap(find.descendant(of: popup, matching: find.byType(IconButton)).first);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 3);
    expect(offered, hasLength(1));
    expect(offered.single, isNotEmpty);
    expect(copied, [offered.single, offered.single]);
    expect(core.pdfEmbed(id: id)!.down, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    expect(popup, findsNothing);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('holding a finger on a word selects it with any tool, and a tap lets go', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    final popup = find.byKey(const ValueKey('pdf-popup'));
    final finger = await tester.startGesture(page.topLeft + const Offset(80, 60));
    await wait(tester, 40);
    await finger.up();
    await wait(tester, 10);
    expect(popup, findsOneWidget);
    expect(core.pdfEmbed(id: id)!.down, 0);
    await tester.tapAt(page.bottomLeft + const Offset(100, -60));
    await wait(tester, 3);
    expect(popup, findsNothing);
    await close(tester);
  });

  testWidgets('marks on text and pen strokes go into the PDF, undo in order with the canvas, and leave with the eraser',
      (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    final original = file().readAsBytesSync();
    await open(tester, pdfTool: PdfTool.canvas);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester);
    await tester.dragFrom(const Offset(120, 400), const Offset(80, 40), kind: PointerDeviceKind.mouse);
    await wait(tester, 100);
    final saved = file().readAsBytesSync();
    expect(saved.sublist(0, original.length), original);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark, PdfInkMark]);

    await undo(tester);
    await undo(tester);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark]);
    await undo(tester, redo: true);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark, PdfInkMark]);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.dragFrom(page.center + const Offset(40, -20), const Offset(0, 90), kind: PointerDeviceKind.stylus);
    await close(tester);
    await wait(tester, 40);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark]);
  });

  testWidgets('marks kept in the canvas never touch the PDF, and the bar has no switch for it', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final original = file().readAsBytesSync();
    core.keepPdfMarksInCanvas(id: id, stay: true);
    await open(tester, pdfTool: PdfTool.canvas);
    expect(find.byTooltip('Where marks are saved'), findsNothing);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 5);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'Ask in class');
    await revealControl(tester, find.text('Done'));
    await tester.tap(find.text('Done'));
    await wait(tester, 100);
    expect(core.pdfMarks(id: id).map((mark) => (mark.page, mark.kind, mark.text)),
        [(2, core.PdfMarkKind.pen, ''), (2, core.PdfMarkKind.note, 'Ask in class')]);

    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    await tester.tap(find.text('Marks'));
    await wait(tester);
    expect(find.text('Drawing · page 3 · Canvelis'), findsOneWidget);
    expect(find.text('Note · page 3 · Canvelis'), findsOneWidget);
    await undo(tester);
    expect(find.text('Note · page 3 · Canvelis'), findsNothing);
    expect(core.pdfMarks(id: id), hasLength(1));
    await close(tester);
    await wait(tester, 20);
    expect(file().readAsBytesSync(), original);
    await open(tester);
    expect(core.pdfEmbed(id: id)!.marksStay, isTrue);
    await close(tester);
  });

  testWidgets('reading aloud says the selection or carries on through the chosen pages, and pauses and stops', (tester) async {
    const channel = MethodChannel('canvelis/speech');
    final messenger = tester.binding.defaultBinaryMessenger;
    final said = <String>[];
    var id = 0;
    var stops = 0;
    var works = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'stop') {
        stops++;
        return null;
      }
      final arguments = call.arguments as Map;
      id = arguments['id'] as int;
      if (works) said.add(arguments['text'] as String);
      return works;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> end([int? which]) async {
      await messenger.handlePlatformMessage(channel.name,
          channel.codec.encodeMethodCall(MethodCall('ended', [which ?? id, true])), (_) {});
      await wait(tester, 5);
    }

    add(link: 'reading.pdf', pages: [(2, 2)]);
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    final page = tester.getRect(find.byType(PdfPagesView));
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Speak aloud'));
    await wait(tester, 5);
    expect(find.text('Reading page 3'), findsOneWidget);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    for (var i = 0; i < 20 && find.text('Reading page 3').evaluate().isNotEmpty; i++) {
      await end();
    }
    expect(find.textContaining('Reading page'), findsNothing);
    final selection = said.join(' ');
    said.clear();

    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Read from here'));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Pause'));
    await wait(tester, 3);
    expect(find.text('Paused on page 3'), findsOneWidget);
    final before = stops;
    await end();
    expect(said, hasLength(1));
    await tester.tap(find.byTooltip('Carry on reading'));
    await wait(tester, 5);
    expect(said, [said.first, said.first]);
    await end(id - 1);
    expect(said, hasLength(2));
    final pages = <String>{};
    for (var i = 0; i < 60 && find.textContaining('Reading page').evaluate().isNotEmpty; i++) {
      pages.add(tester.widget<Text>(find.textContaining('Reading page')).data!);
      await end();
    }
    expect(pages, {'Reading page 3', 'Reading page 4'});
    expect(said.join(' ').length, greaterThan(selection.length));
    expect(said.last, isNot(contains('Page 5')));
    expect(stops, greaterThan(before));

    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Read from here'));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Stop reading'));
    await wait(tester, 5);
    expect(find.textContaining('Reading page'), findsNothing);

    works = false;
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Speak aloud'));
    await wait(tester, 5);
    expect(find.textContaining('no voice'), findsOneWidget);
    expect(find.textContaining('Reading page'), findsNothing);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a note opens again from its marker, changes, and goes when it is emptied', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 5);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'First');
    await revealControl(tester, find.text('Done'));
    await tester.tap(find.text('Done'));
    await wait(tester, 100);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'PDF pages');
    final note = (await marksIn(tester, 2)).single as PdfNoteMark;
    expect(note.text, 'First');

    final sheet = page.deflate(10);
    final marker = Offset(sheet.left + (note.at.x + 0.02) * sheet.width, sheet.top + note.at.y * sheet.width * 600 / 440 + 10);
    for (final (typed, left) in [('Second', ['Second']), ('  ', <String>[])]) {
      await tester.tapAt(marker, kind: PointerDeviceKind.touch);
      await wait(tester, 5);
      await tester.enterText(find.byKey(const ValueKey('pdf-note')), typed);
      await revealControl(tester, find.text('Done'));
      await tester.tap(find.text('Done'));
      await wait(tester, 100);
      expect((await marksIn(tester, 2)).cast<PdfNoteMark>().map((mark) => mark.text), left);
    }
    await close(tester);
  });

  final field = find.byKey(const ValueKey('pdf-note'));

  Future<List<PdfNoteMark>> notesIn(WidgetTester tester, int page) async {
    await wait(tester, 100);
    return (await marksIn(tester, page)).whereType<PdfNoteMark>().toList();
  }

  PdfReading readingOf(WidgetTester tester) => tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;

  Offset onScreen(WidgetTester tester, int index, double x, double y) {
    final reading = readingOf(tester);
    final view = tester.getRect(find.byType(PdfPagesView));
    final sheet = pdfPageRect(reading.scroll!.visible.firstWhere((spot) => spot.index == index), reading.pixelRatio);
    return view.topLeft + Offset(sheet.left + x * sheet.width, sheet.top + y * sheet.height) * (view.width / reading.width);
  }

  Future<void> write(WidgetTester tester, String text) async {
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(tester.state<EditableTextState>(find.descendant(of: field, matching: find.byType(EditableText))).widget.focusNode.hasFocus, isTrue,
        reason: 'typing goes to the note at once');
    tester.testTextInput.enterText(text);
    await tester.pump();
    await revealControl(tester, find.text('Done'));
    await tester.tap(find.text('Done'));
    await wait(tester, 5);
    expect(field, findsNothing);
  }

  for (final canvas in [false, true]) {
    testWidgets('highlight notes survive edit, close, delete and undo, canvas $canvas', (tester) async {
      final id = add(link: 'reading.pdf');
      if (canvas) core.keepPdfMarksInCanvas(id: id, stay: true);
      await open(tester);
      await selectSome(tester, tester.getRect(find.byType(PdfPagesView)));
      await tester.tap(find.byTooltip('Highlight'));
      await wait(tester, 5);
      final reading = readingOf(tester);
      PdfTextMark current() => reading.marking.allMarks().single.mark as PdfTextMark;
      final first = current().lines.first;
      final at = onScreen(tester, 0, (first.left + first.right) / 2, (first.top + first.bottom) / 2);
      await click(tester, at);
      await tester.tap(find.text('Add note'));
      await wait(tester, 3);
      final text = find.byKey(const ValueKey('pdf-comment'));
      final pin = find.byTooltip('Read note');
      Future<void> save(String value) async {
        await tester.enterText(text, value);
        await tester.tap(find.widgetWithText(FilledButton, 'Done'));
        await wait(tester, 5);
        expect(current().comment, value);
      }
      await save('First');
      await undo(tester);
      expect(current().comment, isEmpty);
      expect(pin, findsNothing);
      await undo(tester, redo: true);
      expect(current().comment, 'First');
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.mouse]) {
        await click(tester, tester.getCenter(pin), kind: kind);
        expect(tester.widget<TextField>(text).controller!.text, 'First');
        await tester.enterText(text, 'Keep');
        await tester.tap(find.byTooltip('Close note'));
        await wait(tester, 3);
        expect(current().comment, 'Keep');
        await undo(tester);
        expect(current().comment, 'First');
      }
      await tester.tap(pin);
      await wait(tester, 3);
      await save('Edited');
      await undo(tester);
      expect(current().comment, 'First');
      await tester.tap(pin);
      await wait(tester, 3);
      await tester.tap(find.text('Delete'));
      await wait(tester, 3);
      expect(current().comment, isEmpty);
      expect(pin, findsNothing);
      await undo(tester);
      expect(current().comment, 'First');
      await wait(tester, 65);
      final saved = await marksIn(tester, 2);
      if (canvas) {
        expect(saved, isEmpty);
      } else {
        expect((saved.single as PdfTextMark).comment, 'First');
      }
      await revealControl(tester, find.byTooltip('Contents and marks'));
      await tester.tap(find.byTooltip('Contents and marks'));
      await wait(tester, 3);
      await tester.tap(find.text('Marks'));
      await wait(tester);
      expect(find.text('First'), findsOneWidget);
      await close(tester);
    });
  }

  for (final exit in ['page tap', 'PDF close', 'Escape', 'canvas close']) {
    testWidgets('highlight draft kept on $exit', (tester) async {
      final id = add(link: 'reading.pdf');
      core.keepPdfMarksInCanvas(id: id, stay: true);
      final engine = RustEngine();
      engine.changePdfMarks(id, remove: [], add: [
        AddPdfMark(2, PdfTextMark(id: '0', color: 0xffffd63c, kind: PdfTextMarkKind.highlight,
            lines: [(left: .25, top: .15, right: .4, bottom: .19)], comment: 'First')),
      ]);
      if (exit == 'PDF close') expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
      await open(tester);
      final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      await tester.tapAt(tester.getCenter(find.byTooltip('Read note')));
      await wait(tester, 3);
      final before = core.debugSessionStats().undoLen;
      await tester.enterText(find.byKey(const ValueKey('pdf-comment')), 'Keep');
      switch (exit) {
        case 'page tap':
          await tester.tapAt(tester.getBottomRight(find.byType(PdfPagesView)) - const Offset(30, 30));
        case 'PDF close':
          windows.leaveAll();
        case 'Escape':
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'canvas close':
          windows.keepNotes();
      }
      await wait(tester);
      expect((engine.pdfMarks(id).single.mark as PdfTextMark).comment, 'Keep');
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      await close(tester);
    });
  }

  testWidgets('restoring discarded rasters keeps the reader position and foreign marks', (tester) async {
    File('test/fixtures/pdf/poppler.pdf').copySync('${folder.path}/PDFs/poppler.pdf');
    add(link: 'poppler.pdf', pages: [(0, 1)]);
    await open(tester);
    final reading = readingOf(tester);
    reading.zoomAt(Offset.zero, 1.2);
    await wait(tester);
    await wheel(tester, tester.getCenter(find.byType(PdfPagesView)), 45);
    final place = reading.place;
    expect(place.down, greaterThan(0));
    final marks = reading.pdf.marks[0]!.whereType<PdfTextMark>().toList();
    expect(marks, hasLength(3));
    final pages = reading.pdf.rasters!;
    final key = pages.wholeKey(0, (reading.spotOf(0)!.width * reading.pixelRatio).round());
    Future<List<int>> pixels() async =>
        (await tester.runAsync(() async => (await pages.tile(key)!.toByteData())!.buffer.asUint8List()))!;
    await pumpWork(tester, () => pages.tile(key) != null);
    final before = pages.tile(key)!;
    final original = await pixels();
    pages.memory.relieve(hidden: true);
    expect(pages.whole(0, key.width), isNull);
    expect(before.debugDisposed, isTrue);
    pages.memory.resume();
    await pumpWork(tester, () => pages.tile(key) != null);
    expect(await pixels(), orderedEquals(original));
    expect(reading.place, place);
    expect(reading.pdf.marks[0]!.whereType<PdfTextMark>(), orderedEquals(marks));
    await close(tester);
  });

  testWidgets('comments from another app open read-only on all three text mark kinds', (tester) async {
    File('test/fixtures/pdf/poppler.pdf').copySync('${folder.path}/PDFs/poppler.pdf');
    add(link: 'poppler.pdf', pages: [(0, 1)]);
    await open(tester);
    final pins = find.byTooltip('Read note');
    expect(pins, findsNWidgets(3));
    for (var i = 0; i < 3; i++) {
      await tester.tap(pins.at(i));
      await wait(tester, 3);
      final text = tester.widget<TextField>(find.byKey(const ValueKey('pdf-comment')));
      expect(text.readOnly, isTrue);
      expect(text.controller!.text, 'Check this point');
      expect(find.text('Delete'), findsNothing);
      expect(find.byTooltip('Remove'), findsOneWidget);
      await tester.tap(find.byTooltip('Close note'));
      await wait(tester, 3);
    }
    await close(tester);
  });

  testWidgets('a pinned preview scales the icon and opens the note without pressing Use', (tester) async {
    File('test/fixtures/pdf/poppler.pdf').copySync('${folder.path}/PDFs/poppler.pdf');
    final id = add(link: 'poppler.pdf', pages: [(0, 1)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await open(tester);
    final icons = find.byKey(const ValueKey('pdf-comment-icon'));
    var width = tester.getRect(icons.first).width;
    for (final factor in [1.0, .4, 6.0]) {
      core.zoomAt(x: 380, y: 300, factor: factor);
      coreChanged(tester);
      await wait(tester, 10);
      width *= factor;
      expect(tester.getRect(icons.first).width, closeTo(width, .05));
    }
    await tester.tapAt(tester.getCenter(icons.first));
    await wait(tester);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('pdf-comment'))).controller!.text, 'Check this point');
    await close(tester);
  });

  testWidgets('comment icons follow pages and cards follow App size on framed, pinned and full length pages', (tester) async {
    File('test/fixtures/pdf/poppler.pdf').copySync('${folder.path}/PDFs/poppler.pdf');
    Size? card;
    for (final mode in ['frame', 'pinned', 'column']) {
      for (final scale in [1.0, .75]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: desktop.width / scale, height: desktop.height / scale, frameIntervalUs: BigInt.zero);
        final id = add(link: 'poppler.pdf', pages: [(0, 1)]);
        if (mode != 'frame') expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
        if (mode == 'column') expect(core.setPdfLength(id: id, height: 540), isTrue);
        await open(tester, uiScale: scale);
        final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
        final reading = pdfs.readingOf(id)!;
        final icons = find.byKey(const ValueKey('pdf-comment-icon'));
        final popup = find.byKey(const ValueKey('pdf-popup'));
        final width = tester.getRect(icons.first).width;
        Future<void> checkSize([double zoom = 1]) async {
          final icon = tester.getRect(icons.first);
          expect(icon.width, closeTo(width * zoom, .05), reason: mode);
          expect(icon.height, closeTo(width * zoom, .05), reason: mode);
          await tester.tapAt(icon.center);
          await wait(tester, 3);
          expect(popup, findsOneWidget, reason: '$mode $scale $zoom $icon');
          final rect = tester.getRect(popup);
          card ??= rect.size;
          expect(rect.width, closeTo(card!.width * scale, .05), reason: mode);
          expect(rect.height, closeTo(card!.height * scale, .05), reason: mode);
          await tester.tap(find.byTooltip('Close note'));
          await wait(tester, 2);
        }
        await checkSize();
        if (mode != 'column') {
          for (final zoom in [.3, 1.0, 8.0, 1.0]) {
            final page = tester.renderObject<RenderBox>(find.byType(PdfPagesView));
            reading.zoomAt(page.globalToLocal(tester.getCenter(icons.first)), zoom / reading.scroll!.zoom);
            await wait(tester, 4);
            await checkSize(zoom);
          }
        }
        if (mode != 'frame') {
          final center = tester.getCenter(icons.first) / scale;
          var previous = 1.0;
          for (final zoom in [.3, .1, 1.0, 5.0]) {
            core.zoomAt(x: center.dx, y: center.dy, factor: zoom / previous);
            previous = zoom;
            coreChanged(tester);
            await wait(tester, 8);
            await checkSize(zoom);
          }
        }
        await close(tester);
      }
    }
  });

  testWidgets('the highlight bar adds a note action and keeps the other button sizes', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    await selectSome(tester, tester.getRect(find.byType(PdfPagesView)));
    final popup = find.byKey(const ValueKey('pdf-popup'));
    List<Size> sizes() => [
      tester.getSize(popup),
      for (final button in find.descendant(of: popup, matching: find.byType(IconButton)).evaluate()) button.size!,
    ];
    final selected = sizes();
    final arrow = find.descendant(of: popup, matching: find.byIcon(Icons.arrow_drop_down));
    expect(tester.getCenter(arrow).dx - tester.getCenter(find.byIcon(Icons.border_color)).dx, lessThanOrEqualTo(30));
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester, 5);
    final mark = readingOf(tester).pdf.marks[2]!.single as PdfTextMark;
    final line = mark.lines.first;
    await click(tester, onScreen(tester, 0, (line.left + line.right) / 2, (line.top + line.bottom) / 2));
    expect(find.byTooltip('Remove'), findsOneWidget);
    final marked = sizes();
    expect(marked.first.height, selected.first.height);
    expect(marked.first.width, greaterThan(selected.first.width));
    expect(marked.skip(1), selected.skip(1));
    tester.view.physicalSize = const Size(375, 820);
    await wait(tester, 3);
    expect(tester.getCenter(find.byTooltip('Remove')).dy, tester.getCenter(find.byTooltip('Underline')).dy);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('editing a PDF highlight keeps its id through colour, kind, removal and undo', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    await selectSome(tester, tester.getRect(find.byType(PdfPagesView)));
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester, 5);
    final reading = readingOf(tester);
    PdfTextMark mark() => reading.pdf.marks[2]!.single as PdfTextMark;
    final id = mark().id;
    final line = mark().lines.first;
    final at = onScreen(tester, 0, (line.left + line.right) / 2, (line.top + line.bottom) / 2);
    Future<void> choose(String label) async {
      await click(tester, at);
      await tester.tap(find.byTooltip(label));
      await wait(tester, 5);
    }
    final copied = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await click(tester, at);
    await tester.tap(find.byIcon(Icons.content_copy).last);
    await wait(tester, 2);
    expect(copied, [mark().words]);
    reading.scrollBy(0, 500);
    await tester.pump();
    expect(find.byTooltip('Remove'), findsNothing);
    reading.goTo(2);
    await wait(tester, 3);
    await choose('Highlight color');
    await tester.tap(find.byTooltip('Green'));
    await wait(tester, 5);
    expect(mark().color, 0xFF34C759);
    await choose('Underline');
    expect(mark().kind, PdfTextMarkKind.underline);
    await choose('Highlight');
    expect(mark().color, isNot(pdfLineColor.toARGB32()));
    await undo(tester);
    await choose('Remove');
    expect(reading.pdf.marks[2], isEmpty);
    await undo(tester);
    expect((mark().id, mark().kind), (id, PdfTextMarkKind.underline));
    await undo(tester);
    expect((mark().id, mark().color), (id, 0xFF34C759));
    await wait(tester, 100);
    final saved = (await marksIn(tester, 2)).single;
    expect((saved.id, saved.color), (id, 0xFF34C759));
    await close(tester);
  });

  testWidgets('editing the first of three overlapping canvas strokes keeps order and undo', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final engine = RustEngine();
    expect(engine.changePdfMarks(id, remove: [], add: [
      for (final start in [.2, .3, .4])
        AddPdfMark(2, PdfInkMark(id: PdfMark.newId(), color: 0xFFFFD63C, width: .03, highlighter: true,
            strokes: [[(x: start, y: .3), (x: .6, y: .3)]])),
    ]), isTrue);
    await open(tester);
    List<Object> list() => [for (final entry in engine.pdfMarks(id))
      (entry.mark.id, entry.mark.color, (entry.mark as PdfInkMark).strokes.toString())];
    final before = list();
    await click(tester, onScreen(tester, 0, .5, .3));
    expect(readingOf(tester).marking.edit!.id, '2');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 2);
    expect(find.byTooltip('Remove'), findsNothing);
    await click(tester, onScreen(tester, 0, .24, .3), kind: PointerDeviceKind.stylus);
    expect(find.byTooltip('Underline'), findsNothing);
    await tester.tap(find.byTooltip('Highlight color'));
    await wait(tester, 2);
    await tester.tap(find.byTooltip('Green'));
    await wait(tester, 3);
    expect(list().skip(1), before.skip(1));
    expect(engine.pdfMarks(id).first.mark.color, 0xFF34C759);
    await undo(tester);
    expect(list(), before);
    await close(tester);
  });

  for (final maker in ['poppler', 'ghost']) {
    testWidgets('a tap reads the $maker note without offering edits', (tester) async {
      File('test/fixtures/pdf/$maker.pdf').copySync('${folder.path}/PDFs/$maker.pdf');
      add(link: '$maker.pdf', pages: [(0, 1)]);
      await open(tester);
      readingOf(tester).zoomAt(Offset.zero, .75);
      await wait(tester, 5);
      await click(tester, onScreen(tester, 0, 50 / 300, 240 / 300), kind: PointerDeviceKind.touch);
      final note = tester.widget<TextField>(field);
      expect(note.readOnly, isTrue);
      expect(note.controller!.text, 'Check this point');
      await close(tester);
    });
  }

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      testWidgets('remove a read-only PDF note and undo at $width, dark $dark', (tester) async {
        await tester.runAsync(loadTextFonts);
        File('test/fixtures/pdf/thread.pdf').copySync('${folder.path}/PDFs/thread.pdf');
        final id = add(link: 'thread.pdf', pages: [(0, 1)]);
        core.keepPdfMarksInCanvas(id: id, stay: true);
        await openCanvas(tester, blank: false, size: Size(width.toDouble(), 800), dark: dark,
            settings: DeviceSettings(canvasFolder: folder.path, floatingPaletteVisible: false));
        await wait(tester, 6);
        final reading = readingOf(tester)..zoomAt(Offset.zero, .6);
        await wait(tester, 6);
        await click(tester, onScreen(tester, 0, 140 / 300, 140 / 300));
        expect(tester.widget<TextField>(field).readOnly, isTrue);
        expect(find.byTooltip('Remove'), findsOneWidget);
        await keep(tester, 'note-$width-${dark ? "dark" : "light"}');
        await tester.tap(find.byTooltip('Remove'));
        await wait(tester, 6);
        expect(reading.marking.allMarks().map((m) => m.mark).whereType<PdfNoteMark>(), isEmpty);
        await undo(tester);
        expect(reading.marking.allMarks().map((m) => m.mark).whereType<PdfNoteMark>(), hasLength(2));
        await close(tester);
      });
    }
  }

  testWidgets('a foreign highlight offers only removal and both erasers respect a locked PDF', (tester) async {
    File('test/fixtures/pdf/thread.pdf').copySync('${folder.path}/PDFs/thread.pdf');
    add(link: 'thread.pdf', pages: [(0, 1)]);
    await open(tester);
    final reading = readingOf(tester)..zoomAt(Offset.zero, .65);
    await wait(tester, 5);
    final marking = reading.marking;
    final highlight = onScreen(tester, 0, .3, .2);
    await click(tester, highlight);
    expect(find.byTooltip('Highlight'), findsNothing);
    expect(find.text('Add note'), findsNothing);
    await tester.tap(find.byTooltip('Remove'));
    await wait(tester, 4);
    expect(marking.allMarks().where((m) => m.mark is PdfTextMark), isEmpty);
    await undo(tester);
    expect(marking.allMarks().where((m) => m.mark is PdfTextMark), hasLength(1));
    final sheet = reading.spotOf(0)!;
    final ink = Offset(sheet.left + sheet.width * 45 / 300, sheet.top + sheet.height * 245 / 300);
    final contents = reading.pdf.contents!;
    reading.pdf.contents = (book: contents.book, sizes: contents.sizes, readOnly: true, stamp: contents.stamp);
    await click(tester, onScreen(tester, 0, 140 / 300, 140 / 300));
    expect(tester.widget<TextField>(field).readOnly, isTrue);
    expect(find.byTooltip('Remove'), findsNothing);
    await tester.tap(find.text('Done'));
    await wait(tester, 3);
    final erased = <String, RemovePdfMark>{};
    marking.collectErase(ink, 5, {}, erased);
    expect(erased, isEmpty);
    marking.erase(ink, ink);
    marking.endErasing();
    expect(marking.allMarks(), hasLength(4));
    reading.pdf.contents = contents;
    marking.collectErase(ink, 5, {}, erased);
    expect(erased.values.single.mark, isA<PdfInkMark>());
    marking.erase(ink, ink);
    marking.endErasing();
    await wait(tester, 5);
    expect(marking.allMarks().where((m) => m.mark is PdfInkMark), isEmpty);
    await undo(tester);
    expect(marking.allMarks(), hasLength(4));
    await close(tester);
  });

  testWidgets('a foreign mark cannot be edited or dragged', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final reading = readingOf(tester);
    reading.pdf.marks[2] = const [
      PdfTextMark(id: 'other', color: 0xFFFFD63C, kind: PdfTextMarkKind.highlight,
          lines: [(left: .2, top: .2, right: .6, bottom: .3)]),
      PdfNoteMark(id: 'other-note', color: 0xFFC98A00, at: (x: .3, y: .25), text: 'Read'),
    ];
    await click(tester, onScreen(tester, 0, .5, .25));
    expect(find.byTooltip('Remove'), findsNothing);
    final at = onScreen(tester, 0, .31, .26);
    await tester.dragFrom(at, const Offset(70, 20));
    await wait(tester, 3);
    expect(reading.marking.note, isNull);
    await click(tester, at);
    expect(tester.widget<TextField>(field).readOnly, isTrue);
    await close(tester);
  });

  for (final resolved in [false, true]) {
    for (final mode in ['jitter', 'palm', 'drag back']) {
      testWidgets('Select pen double tap with $mode and lookup resolved $resolved', (tester) async {
        add(link: 'reading.pdf');
        await open(tester);
        final at = onScreen(tester, 0, .6, .5);
        final first = await tester.createGesture(kind: PointerDeviceKind.stylus);
        await first.down(at, timeStamp: const Duration(milliseconds: 20));
        if (resolved) await wait(tester, 3);
        if (mode == 'jitter') await first.moveBy(const Offset(1, 0), timeStamp: const Duration(milliseconds: 90));
        await first.up(timeStamp: const Duration(milliseconds: 100));
        final second = await tester.createGesture(kind: PointerDeviceKind.stylus);
        await second.down(at, timeStamp: const Duration(milliseconds: 120));
        if (resolved) await wait(tester, 3);
        if (mode == 'palm') {
          final palm = await tester.createGesture();
          await palm.down(at + const Offset(60, 0), timeStamp: const Duration(milliseconds: 150));
          await palm.up(timeStamp: const Duration(milliseconds: 170));
        }
        if (mode == 'drag back') {
          await second.moveBy(const Offset(0, -50), timeStamp: const Duration(milliseconds: 150));
          await second.moveTo(at, timeStamp: const Duration(milliseconds: 180));
        }
        await second.up(timeStamp: const Duration(milliseconds: 200));
        await wait(tester, 7);
        expect(field, mode == 'drag back' ? findsNothing : findsOneWidget);
        await close(tester);
      });
    }

    testWidgets('Select pen double tap adds one blank note with lookup resolved $resolved', (tester) async {
      final id = add(link: 'reading.pdf');
      core.keepPdfMarksInCanvas(id: id, stay: true);
      await open(tester);
      final at = onScreen(tester, 0, .6, .5);
      final before = core.debugSessionStats().undoLen;
      for (final ms in [100, 200]) {
        final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
        if (resolved) await wait(tester, 3);
        await pen.up(timeStamp: Duration(milliseconds: ms));
        await tester.pump();
        if (ms == 100) expect(field, findsNothing);
      }
      await wait(tester, 5);
      await write(tester, 'Once');
      expect(core.pdfMarks(id: id).single.text, 'Once');
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      await close(tester);
    });

    testWidgets('Select pen cancel drops text and allows retry with lookup resolved $resolved', (tester) async {
      add(link: 'reading.pdf');
      await open(tester);
      final reading = readingOf(tester);
      final line = (await tester.runAsync(() => reading.pdf.text(2)))!.box(170);
      final at = onScreen(tester, 0, (line.left + line.right) / 2, (line.top + line.bottom) / 2);
      final before = core.debugSessionStats().undoLen;
      final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
      await pen.moveBy(const Offset(110, 0));
      if (resolved) {
        await wait(tester, 5);
        expect(reading.picker.text, isNotEmpty);
      }
      await pen.cancel();
      await wait(tester, 5);
      expect(reading.picker.picking, isFalse);
      expect(reading.picker.isEmpty, isTrue);
      expect(core.debugSessionStats().undoLen, before);
      await tester.dragFrom(at, const Offset(110, 0), kind: PointerDeviceKind.stylus);
      await wait(tester);
      expect(reading.picker.text, isNotEmpty);
      await close(tester);
    });
  }

  testWidgets('a cancelled Select pen tap breaks a blank double tap', (tester) async {
    add(link: 'reading.pdf');
    await open(tester);
    final at = onScreen(tester, 0, .6, .5);
    for (final ms in [100, 150, 200]) {
      final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
      if (ms == 150) {
        await pen.cancel();
      } else {
        await pen.up(timeStamp: Duration(milliseconds: ms));
      }
    }
    await wait(tester, 5);
    expect(field, findsNothing);
    await close(tester);
  });

  testWidgets('a pen owns its note drag through palm and mouse contacts until cancel or up', (tester) async {
    final id = add(link: 'reading.pdf');
    core.keepPdfMarksInCanvas(id: id, stay: true);
    await open(tester);
    final marking = readingOf(tester).marking;
    marking.addNoteAt((index: 0, x: .5, y: .5));
    await wait(tester, 3);
    await write(tester, 'Keep');
    final at = onScreen(tester, 0, .5, .5);
    final before = core.debugSessionStats().undoLen;
    final original = core.pdfMarks(id: id).single.places.first;
    for (final cancel in [true, false]) {
      final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
      await pen.moveBy(const Offset(40, 0));
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
        final second = await tester.startGesture(at, kind: kind);
        await second.moveBy(const Offset(-30, 0));
        await second.up();
        expect(marking.dragging, isTrue);
      }
      await pen.moveBy(const Offset(20, 0));
      if (cancel) {
        await pen.cancel();
      } else {
        await pen.up();
      }
      await wait(tester, 3);
      expect(marking.notePointer, isNull);
      final note = core.pdfMarks(id: id).single;
      expect(note.text, 'Keep');
      expect(note.places.first, cancel ? equals(original) : greaterThan(original));
      expect(core.debugSessionStats().undoLen, cancel ? before : before + BigInt.one);
    }
    await close(tester);
  });

  for (final canvas in [true, false]) {
    testWidgets('pen erase cancel preserves ink and history before retry, canvas $canvas', (tester) async {
      final id = add(link: 'reading.pdf');
      core.keepPdfMarksInCanvas(id: id, stay: canvas);
      await open(tester, pdfTool: PdfTool.eraser);
      final reading = readingOf(tester);
      final at = onScreen(tester, 0, .5, .5);
      final view = tester.renderObject<RenderBox>(find.byType(PdfPagesView));
      final local = view.globalToLocal(at);
      final marking = reading.marking;
      expect(marking.startStroke(local, (color: 0xff204060, width: 4, highlighter: false)), isTrue);
      marking.moveStroke(local + const Offset(40, 0));
      marking.endStroke();
      await wait(tester);
      final before = core.debugSessionStats().undoLen;
      final original = marking.allMarks().single.mark.id;
      final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
      await pen.moveBy(const Offset(20, 0));
      await pen.cancel();
      await wait(tester, 5);
      expect(marking.allMarks().single.mark.id, original);
      expect(core.debugSessionStats().undoLen, before);
      await tester.dragFrom(at, const Offset(30, 0), kind: PointerDeviceKind.stylus);
      await wait(tester);
      expect(marking.allMarks(), isEmpty);
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      await undo(tester);
      expect(marking.allMarks(), hasLength(1));
      await close(tester);
    });
  }

  for (final canvas in [true, false]) {
    testWidgets('dragging a note across pages clamps it and preserves typed text, canvas $canvas', (tester) async {
      final id = add(link: 'reading.pdf', pages: [(2, 7)]);
      core.keepPdfMarksInCanvas(id: id, stay: canvas);
      await open(tester, pdfTool: PdfTool.pen);
      final reading = readingOf(tester)..zoomAt(Offset.zero, .4);
      await wait(tester);
      reading.marking.addNoteAt((index: 0, x: .5, y: .5));
      await wait(tester, 3);
      await write(tester, 'First');
      final at = onScreen(tester, 0, .5, .5);
      final edge = onScreen(tester, 1, 1, .2);
      final original = reading.marking.allMarks().single.mark;
      expect(reading.marking.drawnOver(2), hasLength(1));
      final cancel = await tester.startGesture(at);
      await cancel.moveTo(edge);
      await tester.pump();
      expect(reading.marking.drawnOver(2), isEmpty);
      expect(reading.marking.drawnOver(3), hasLength(1));
      await cancel.cancel();
      expect(reading.marking.drawnOver(2), hasLength(1));
      for (final escape in [false, true]) {
        final held = await tester.startGesture(at);
        await held.moveTo(edge);
        await tester.pump();
        if (escape) {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          final second = await tester.startGesture(at);
          await second.up();
        }
        await held.up();
        expect(reading.marking.drawnOver(2), hasLength(1));
        expect(reading.marking.drawnOver(3), isEmpty);
        expect(reading.picker.isEmpty, isTrue);
      }
      final tap = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
      await tap.moveBy(const Offset(2, 0));
      await tap.up();
      await wait(tester, 3);
      await tester.enterText(field, 'Changed');
      final steps = core.debugSessionStats().undoLen;
      final drag = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
      await drag.moveTo(edge);
      await tester.pump();
      await drag.up();
      await wait(tester, 100);
      expect(core.debugSessionStats().undoLen, steps + BigInt.one);
      expect(reading.focus.hasFocus, isTrue);
      final moved = reading.marking.allMarks().single;
      expect((moved.page, moved.mark.id, (moved.mark as PdfNoteMark).text), (3, original.id, 'Changed'));
      expect(moved.mark.boundsOn(reading.pdf.contents!.sizes[3]).right, closeTo(1, .001));
      if (!canvas) expect((await marksIn(tester, 3)).single.id, original.id);
      await undo(tester);
      expect(core.debugSessionStats().undoLen, steps);
      final back = reading.marking.allMarks().single;
      expect((back.page, (back.mark as PdfNoteMark).text), (2, 'First'));
      expect(reading.marking.drawnOver(2), hasLength(1));
      await undo(tester, redo: true);
      await close(tester);
      await open(tester);
      expect((readingOf(tester).marking.allMarks().single.mark as PdfNoteMark).text, 'Changed');
      await close(tester);
    });
  }

  for (final scale in [1.0, 0.75]) {
    testWidgets('a double click on an empty part of a page writes a note there, at a UI scale of $scale', (tester) async {
      add(link: 'reading.pdf', pages: [(2, 7)]);
      await open(tester, uiScale: scale, pdfTool: PdfTool.canvas);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await wait(tester, 3);
      Offset at(double x, double y) => onScreen(tester, 0, x, y);
      final size = readingOf(tester).pdf.contents!.sizes[2];
      Offset middle(PdfNoteMark note) => Offset(note.at.x + pdfNoteSide / 2 / size.width, note.at.y + pdfNoteSide / 2 / size.height);

      final steps = core.debugSessionStats().undoLen;
      await click(tester, at(.6, .5));
      expect(field, findsNothing, reason: 'one click writes nothing');
      await click(tester, at(.6, .5), times: 2);
      expect(field, findsOneWidget);
      await revealControl(tester, find.text('Done'));
      await tester.tap(find.text('Done'));
      expect(await notesIn(tester, 2), isEmpty, reason: 'an empty note leaves nothing');
      expect(core.debugSessionStats().undoLen, steps);

      await click(tester, at(.6, .5), times: 2);
      await write(tester, 'First');
      expect(middle((await notesIn(tester, 2)).single), within(distance: .003, from: const Offset(.6, .5)));
      await undo(tester);
      expect(await notesIn(tester, 2), isEmpty);
      await undo(tester, redo: true);
      expect((await notesIn(tester, 2)).single.text, 'First');

      await click(tester, at(.6, .5), times: 2);
      expect(tester.widget<TextField>(field).controller!.text, 'First', reason: 'a note opens, and none is added over it');
      await revealControl(tester, find.text('Done'));
      await tester.tap(find.text('Done'));
      await wait(tester, 5);

      await click(tester, at(.999, .55), times: 2, kind: PointerDeviceKind.stylus);
      await write(tester, 'Edge');
      final edge = (await notesIn(tester, 2)).singleWhere((note) => note.text == 'Edge').boundsOn(size);
      expect(edge.right, closeTo(1, .001));
      expect((edge.top + edge.bottom) / 2, closeTo(.55, .003));

      await click(tester, at(-.012, .5), times: 2);
      expect(field, findsNothing, reason: 'the desk takes no notes');

      final line = (await tester.runAsync(() => readingOf(tester).pdf.text(2)))!.linesOf((first: 0, count: 4)).first;
      await click(tester, at((line.left + line.right) / 2, (line.top + line.bottom) / 2), times: 2);
      expect(field, findsNothing);
      expect(readingOf(tester).picker.text, 'Page');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await click(tester, at(.6, .53));
      await tester.dragFrom(at(.5, .5), at(.7, .5) - at(.5, .5), kind: PointerDeviceKind.mouse);
      expect((await notesIn(tester, 2)).map((note) => note.text), ['Edge']);
      await close(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a note lands under the click on turned, cropped and zoomed pages at a UI scale of $scale', (tester) async {
      add(link: 'reading.pdf', pages: [(4, 2)]);
      await open(tester, uiScale: scale);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await wait(tester, 3);
      for (final (index, zoom) in [(0, 1.0), (1, 1.9)]) {
        final reading = readingOf(tester)..goTo(4 + index);
        reading.zoomAt(const Offset(200, 100), zoom);
        await wait(tester);
        final view = tester.getRect(find.byType(PdfPagesView));
        final press = view.center + const Offset(37, 61);
        final spot = reading.scroll!.visible.firstWhere((spot) => spot.index == index);
        final from = onScreen(tester, index, 0, 0);
        final to = onScreen(tester, index, 1, 1);
        final wanted = Offset((press.dx - from.dx) / (to.dx - from.dx), (press.dy - from.dy) / (to.dy - from.dy));
        expect(spot.index, index);
        await click(tester, press, times: 2);
        await write(tester, 'Here $index');
        final note = (await notesIn(tester, 4 + index)).single;
        final size = reading.pdf.contents!.sizes[4 + index];
        expect(Offset(note.at.x + pdfNoteSide / 2 / size.width, note.at.y + pdfNoteSide / 2 / size.height),
            within(distance: .004, from: wanted), reason: 'page ${4 + index}');
      }
      await close(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('a double tap writes a note kept in the canvas, and selects a word', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    core.keepPdfMarksInCanvas(id: id, stay: true);
    await open(tester);
    Offset at(double x, double y) => onScreen(tester, 0, x, y);
    await click(tester, at(.6, .5), times: 2, kind: PointerDeviceKind.touch);
    await write(tester, 'By hand');
    expect((RustEngine().pdfMarks(id).single.mark as PdfNoteMark).text, 'By hand');
    final line = (await tester.runAsync(() => readingOf(tester).pdf.text(2)))!.linesOf((first: 0, count: 4)).first;
    await click(tester, at((line.left + line.right) / 2, (line.top + line.bottom) / 2), times: 2, kind: PointerDeviceKind.touch);
    expect(readingOf(tester).picker.text, 'Page');
    expect(field, findsNothing);
    await close(tester);
  });

  testWidgets('going to a page lands on the nearest chosen one', (tester) async {
    final id = add();
    await open(tester);
    for (final (typed, page) in [('6', 5), ('999', 6), ('1', 2)]) {
      await openSettings(tester, id);
      await tester.tap(find.byKey(const ValueKey('pdf-page')));
      await wait(tester, 3);
      await tester.enterText(find.byKey(const ValueKey('pdf-page-field')), typed);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await wait(tester);
      expect(core.pdfEmbed(id: id)!.page, page, reason: typed);
    }
    await close(tester);
  });

  testWidgets('tablet finger moves the window by its title', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    await openPill(tester, id);
    await tester.drag(find.byTooltip('Search').first, const Offset(40, 30));
    await wait(tester, 3);
    expect(tester.getRect(window(id)), before);
    await openPill(tester, id);
    await tester.drag(gripOf(id), const Offset(40, 30));
    await wait(tester, 3);
    expect(tester.getRect(window(id)), before.shift(const Offset(40, 30)));
    await close(tester);
  });

  testWidgets('tablet Select scrolls from a blank margin with a pen', (tester) async {
    final id = add(link: 'reading.pdf');
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.dragFrom(page.centerLeft + const Offset(12, 0), const Offset(0, -120), kind: PointerDeviceKind.stylus);
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0));
    await close(tester);
  });

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
    testWidgets('tablet Select starting on text selects with $kind', (tester) async {
      add(link: 'reading.pdf');
      final size = kind == PointerDeviceKind.touch ? const Size(375, 740) : const Size(820, 1180);
      await open(tester, size: size);
      final reading = readingOf(tester);
      final line = (await tester.runAsync(() => reading.pdf.text(2)))!.box(170);
      final at = onScreen(tester, 0, (line.left + line.right) / 2, (line.top + line.bottom) / 2);
      await tester.dragFrom(at, const Offset(110, 0), kind: kind);
      await wait(tester);
      expect(reading.picker.text, isNotEmpty);
      final popup = tester.getRect(find.byKey(const ValueKey('pdf-popup')));
      expect(popup.intersect(Offset.zero & size), popup);
      expect(tester.getSize(find.byTooltip('Highlight color')).width, greaterThanOrEqualTo(44));
      await close(tester);
    });
  }

  testWidgets('a second finger turns Select on text into a pinch', (tester) async {
    add(link: 'reading.pdf');
    await open(tester);
    final reading = readingOf(tester);
    final box = (await tester.runAsync(() => reading.pdf.text(2)))!.box(0);
    final at = onScreen(tester, 0, (box.left + box.right) / 2, (box.top + box.bottom) / 2);
    final first = await tester.startGesture(at);
    await wait(tester, 6);
    await first.moveBy(const Offset(30, 0));
    await wait(tester, 5);
    expect(reading.picker.text, isNotEmpty);
    final second = await tester.startGesture(at + const Offset(100, 0));
    await second.moveBy(const Offset(80, 0));
    await second.up();
    await first.up();
    await wait(tester, 3);
    expect(reading.scroll!.zoom, greaterThan(1));
    expect(reading.picker.isEmpty, isTrue);
    await close(tester);
  });

  testWidgets('tablet canvas pen erases on hold then writes again', (tester) async {
    add(link: 'reading.pdf');
    await open(tester, pdfTool: PdfTool.canvas);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    final at = tester.getCenter(find.byType(PdfPagesView));
    Future<void> draw() async {
      await tester.dragFrom(at, const Offset(80, 40), kind: PointerDeviceKind.stylus);
      await wait(tester);
      expect(readingOf(tester).pdf.marks[2], hasLength(1));
    }
    await draw();
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 510));
    await pen.moveBy(const Offset(40, 20));
    await pen.up();
    await wait(tester);
    expect(readingOf(tester).pdf.marks[2] ?? [], isEmpty);
    await draw();
    await close(tester);
  });

  testWidgets('dragging a page scrolls it and only the title moves the window', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    await tester.dragFrom(before.center, const Offset(30, -200), kind: PointerDeviceKind.touch);
    await wait(tester);
    expect(tester.getRect(window(id)), before);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0.1));
    await openPill(tester, id);
    await tester.dragFrom(tester.getCenter(gripOf(id)), const Offset(40, 30),
        kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getRect(window(id)), before.shift(const Offset(40, 30)));
    await close(tester);
  });

  testWidgets('the lower right corner gives the pages more or less room at the scale they have', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    await openPill(tester, id);
    await tester.dragFrom(before.bottomRight - const Offset(10, 10), const Offset(200, -100), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    final after = tester.getRect(window(id));
    expect(after.size, Size(before.width + 200, before.height - 100));
    expect(tester.getSize(find.byType(PdfWindow)), after.size);
    await _pullLeft(tester, id, by: .5);
    final scaled = tester.getRect(window(id));
    final zoom = _zoom(tester, id);
    expect(zoom, closeTo(.5, 1e-3));
    await openPill(tester, id);
    await tester.dragFrom(scaled.bottomRight - const Offset(10, 10), const Offset(60, 40), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getRect(window(id)).size, within(distance: .01, from: Size(scaled.width + 60, scaled.height + 40)));
    expect(_zoom(tester, id), closeTo(zoom, 1e-9));
    await openPill(tester, id);
    await tester.dragFrom(tester.getRect(window(id)).bottomRight - const Offset(10, 10), const Offset(-900, -900),
        kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getSize(find.byType(PdfWindow)), within(distance: .01, from: Size(embedWindowMin.width, embedWindowMin.height - embedBarHeight)), reason: 'the least size counts in page units');
    expect(_zoom(tester, id), closeTo(zoom, 1e-9));
    await _pullLeft(tester, id, by: .9);
    expect(_zoom(tester, id), closeTo(zoom, 1e-9), reason: 'already as small as it can be, so it stays');
    await _pullLeft(tester, id, by: 1.5);
    expect(_zoom(tester, id), closeTo(zoom * 1.5, 1e-3));
    await close(tester);
  });

  testWidgets('the lower left corner scales the bar, the text and the pages together, and nothing reflows', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    final page = tester.getSize(find.byType(PdfPagesView));
    await openPill(tester, id);
    final bar = tester.getRect(faceOf(id)).height;
    void expectScaled() {
      final after = tester.getRect(window(id));
      final k = after.width / before.width;
      expect(after.height / before.height, closeTo(k, 1e-9));
      expect(after.topRight, offsetMoreOrLessEquals(before.topRight, epsilon: .01));
      expect(tester.getSize(find.byType(PdfPagesView)), page);
      expect(tester.getRect(faceOf(id)).height, closeTo(bar, .01));
    }

    final corner = await tester.startGesture(before.bottomLeft + const Offset(10, -10), kind: PointerDeviceKind.mouse);
    for (var step = 1; step <= 6; step++) {
      await corner.moveBy(Offset(before.width / 20, -before.height / 20));
      await tester.pump();
      expectScaled();
    }
    await corner.up();
    await wait(tester, 3);
    expectScaled();
    expect(tester.getRect(window(id)).width, closeTo(before.width * .7, .01));
    await _pullLeft(tester, id, by: 9);
    expectScaled();
    expect(tester.getRect(window(id)).width, greaterThan(before.width));
    await _pullLeft(tester, id, by: 0);
    expectScaled();
    final smallest = tester.getRect(find.byType(PdfPagesView));
    expect(smallest.shortestSide, closeTo(floatingMinSide, .01), reason: 'as small as a pinned one');
    await _pullLeft(tester, id, by: 2);
    expectScaled();
    expect(tester.getRect(find.byType(PdfPagesView)).shortestSide, greaterThan(floatingMinSide * 1.5));
    await close(tester);
  });

  testWidgets('text, marks, the pen, notes and the wheel land where they should in a scaled window', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester, pdfTool: PdfTool.canvas);
    final popup = find.byKey(const ValueKey('pdf-popup'));
    var ink = 0;
    for (final by in [1.0, .6, 2.0]) {
      await _pullLeft(tester, id, by: by);
      final zoom = _zoom(tester, id);
      expect(tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pixelRatio, closeTo(zoom, 1e-9), reason: 'the pages are drawn for the size they have');
      final page = tester.getRect(find.byType(PdfPagesView));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.dragFrom(page.topLeft + const Offset(60, 40) * zoom, const Offset(300, 60) * zoom, kind: PointerDeviceKind.mouse);
      await wait(tester);
      final line = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pickedRect!;
      expect((line.left - 60).abs(), lessThan(12), reason: 'the text under the pointer is chosen at $zoom');
      final bar = tester.getRect(popup);
      if (line.top * zoom >= bar.height + 8) {
        expect(bar.bottom + 8, closeTo(page.top + line.top * zoom, .5));
      } else {
        expect(bar.top, closeTo(page.top + line.bottom * zoom + 8, .5));
      }
      if (zoom < 1) {
        final field = find.byKey(const ValueKey('pdf-note'));
        await tester.tap(find.byTooltip('Add note'));
        await wait(tester, 5);
        await tester.enterText(field, 'Small print');
        await revealControl(tester, find.text('Done'));
        await tester.tap(find.text('Done'));
        await wait(tester, 100);
        final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
        final sheet = pdfPageRect(reading.scroll!.visible.first, reading.pixelRatio);
        final at = (await marksIn(tester, 2)).whereType<PdfNoteMark>().single.at;
        await tester.tapAt(page.topLeft + Offset(sheet.left + (at.x + .02) * sheet.width, sheet.top + at.y * sheet.height + 10) * zoom, kind: PointerDeviceKind.touch);
        await wait(tester, 5);
        expect(tester.widget<TextField>(field).controller!.text, 'Small print', reason: 'a note opens from its marker at $zoom');
        await revealControl(tester, find.text('Done'));
        await tester.tap(find.text('Done'));
        await wait(tester, 5);
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.dragFrom(page.center, Offset(80, 40 + 20.0 * ink) * zoom, kind: PointerDeviceKind.stylus);
      await wait(tester, 100);
      final strokes = (await marksIn(tester, 2)).whereType<PdfInkMark>().toList();
      expect(strokes, hasLength(++ink));
      final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final sheet = pdfPageRect(reading.scroll!.visible.first, reading.pixelRatio);
      final (:x, :y) = strokes.last.strokes.first.first;
      expect(Offset(sheet.left + x * sheet.width, sheet.top + y * sheet.height),
          within(distance: 1.5, from: page.size.center(Offset.zero) / zoom), reason: 'the stroke starts under the pen at $zoom');
    }
    final down = core.pdfEmbed(id: id)!.down;
    await wheel(tester, tester.getCenter(find.byType(PdfPagesView)), 200);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(down));
    await close(tester);
  });

  testWidgets('a scaled window keeps its scale when it is pinned and floated again', (tester) async {
    final id = add();
    await open(tester);
    await _pullLeft(tester, id, by: .6);
    final before = tester.getRect(window(id));
    await openPill(tester, id);
    await tester.pump(const Duration(milliseconds: 400));
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Pin to canvas'));
    await tester.tap(find.byTooltip('Pin to canvas'));
    await wait(tester);
    final pinned = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).pinnedEmbeds.single;
    expect(pinned.pageZoom, closeTo(.6, 1e-3));
    final page = before;
    expect(pinned.pictureRect, rectMoreOrLessEquals(page, epsilon: .01));
    expect(tester.getCenter(pillOf(id)).dy, lessThan(page.top));
    expect(core.floatEmbed(id: id), isTrue);
    await wait(tester);
    expect(tester.getRect(window(id)), rectMoreOrLessEquals(before, epsilon: .01));
    expect(tester.getSize(find.byType(PdfWindow)), within(distance: .02, from: const Size(540, 451)));
    await close(tester);
  });

  testWidgets('the keys scale a window as its lower left corner does', (tester) async {
    final id = add();
    await open(tester);
    await openPill(tester, id);
    await tester.pump();
    final before = tester.getRect(window(id));
    final layer = tester.state<FloatingLayerState>(find.byType(FloatingLayer));
    layer.step(id, resize: -54);
    await wait(tester, 3);
    expect(tester.getRect(window(id)), rectMoreOrLessEquals((before.topLeft - const Offset(0, embedBarHeight * .1)) & before.size * .9, epsilon: .01));
    expect(tester.getSize(find.byType(PdfWindow)), within(distance: .01, from: before.size));
    layer.step(id, resize: 5000);
    await wait(tester, 3);
    expect(tester.getSize(find.byType(PdfWindow)), within(distance: .01, from: before.size), reason: 'it grows no further than the screen');
    expect(tester.getRect(window(id)).height, greaterThan(before.height));
    layer.step(id, resize: -5000);
    await wait(tester, 3);
    final undo = core.canUndo();
    expect(tester.getRect(find.byType(PdfPagesView)).shortestSide, closeTo(floatingMinSide, .01));
    final smallest = tester.getRect(window(id));
    layer.step(id, resize: -10);
    await wait(tester, 3);
    core.undo();
    coreChanged(tester);
    await wait(tester, 3);
    expect(undo, isTrue);
    expect(tester.getRect(window(id)).height, greaterThan(smallest.height), reason: 'a step that changes nothing is not a step to undo');
    await close(tester);
  });

  testWidgets('a pinned window shows the same pages and floats back where it was', (tester) async {
    final id = add();
    await open(tester);
    await wheel(tester, tester.getCenter(window(id)), 900);
    final before = tester.getRect(window(id));
    final place = core.pdfEmbed(id: id)!;
    await openPill(tester, id);
    await tester.pump(const Duration(milliseconds: 400));
    await wait(tester, 3);
    await revealControl(tester, find.byTooltip('Pin to canvas'));
    await tester.tap(find.byTooltip('Pin to canvas'));
    await wait(tester);
    expect(window(id), findsNothing);
    final frame = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final pinned = frame.pinnedEmbeds.single;
    expect(pinned.kind, core.EmbedKind.pdf);
    expect(pinned.rect[1], closeTo(before.top, 0.01));
    expect(core.floatEmbed(id: id), isTrue);
    await wait(tester);
    expect(tester.getRect(window(id)), rectMoreOrLessEquals(before, epsilon: 0.01));
    expect((core.pdfEmbed(id: id)!.page, core.pdfEmbed(id: id)!.down), (place.page, place.down));
    await close(tester);
  });

  testWidgets('the contents list the chosen chapters and go to them, covering a narrow window until then', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    expect(find.text('1 Memory'), findsNothing);
    expect(find.text('2 Caches'), findsOneWidget);
    await tester.tap(find.text('What to evict'));
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 5);
    expect(find.text('2 Caches'), findsOneWidget);
    await close(tester);
    await open(tester, size: const Size(400, 800));
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    await tester.tap(find.text('Writing back'));
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 7);
    expect(find.text('Writing back'), findsNothing);
    await close(tester);
  });

  for (final count in [0, 1, 2]) {
    testWidgets('Ctrl F searches the canvas with $count untouched PDFs', (tester) async {
      for (var i = 0; i < count; i++) {
        add();
      }
      await open(tester);
      final focus = FocusManager.instance.primaryFocus;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await wait(tester, 3);
      expect(find.text('Search this canvas'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.text('Search this canvas'), findsNothing);
      expect(FocusManager.instance.primaryFocus, same(focus));
      await close(tester);
    });
  }

  for (final state in [core.FloatingState.closed, core.FloatingState.minimized]) {
    testWidgets('canvas search opens a ${state.name} PDF by name', (tester) async {
      final id = add();
      core.setFloatingEmbedState(id: id, state: state);
      await open(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await wait(tester, 3);
      await tester.tap(find.byTooltip('Search filters'));
      await tester.pumpAndSettle();
      expect(find.text('Include PDF names'), findsOneWidget);
      expect(find.text('Include canvas names'), findsNothing);
      expect(find.text('Include folder names'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Outline');
      await tester.pump(const Duration(milliseconds: 260));
      await pumpUntilFound(tester, find.text('PDF'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await wait(tester, 4);
      expect(core.listEmbeds().single.state, core.FloatingState.open);
      await close(tester);
    });
  }

  testWidgets('the search button focuses the field and Cmd F returns to the last of two PDFs', (tester) async {
    add();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    await openPill(tester, id);
    await tester.tap(pillButton(id, 'Search'));
    await wait(tester, 3);
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await wait(tester, 3);
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    await tester.enterText(field, 'evict');
    await wait(tester, 40);
    expect(find.text('1 of 8'), findsOneWidget);
    await close(tester);
  });

  testWidgets('Ctrl F keeps search on the screen across twenty steps and Escape closes it', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 3);
    final field = find.byKey(const ValueKey('pdf-search-field'));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    final bar = find.byType(PdfSearchBar);
    final start = tester.getRect(bar);
    final pages = tester.getRect(find.byType(PdfPagesView));
    expect(start.topRight, within(distance: 1, from: pages.topRight + const Offset(-8, 8)));
    await tester.enterText(field, 'evict');
    await wait(tester, 40);
    for (var i = 0; i < 20; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('${(i + 1) % 8 + 1} of 8'), findsOneWidget);
      expect(tester.getRect(bar), start);
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.text('4 of 8'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    expect(field, findsNothing);
    await close(tester);
  });

  testWidgets('search steps through the chosen pages and typing never reaches the canvas', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    core.Tool tool() => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;
    final before = tool();
    final undo = core.canUndo();
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('pdf-search-field'))).focusNode!.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.pump();
    expect(tool(), before);
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'evict');
    await wait(tester, 40);
    expect(find.text('1 of 8'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous match'));
    await wait(tester);
    expect(find.text('8 of 8'), findsOneWidget);
    expect(core.pdfEmbed(id: id)!.page, greaterThan(6));
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'Memory');
    await wait(tester, 40);
    expect(find.text('No matches'), findsOneWidget);
    await tester.tap(find.byTooltip('Close search'));
    await wait(tester, 3);
    await revealControl(tester, find.byKey(const ValueKey('pdf-page')));
    expect(find.byKey(const ValueKey('pdf-page')), findsOneWidget);
    expect(tool(), before);
    expect(core.canUndo(), undo);
    await close(tester);
  });
}
