import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/app/pdf_marks.dart' show PdfInkMark;
import 'package:canvelis/canvas/app/values.dart' show PointerSample;
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/embeds/pdf_column_ink.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_scene.dart';
import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/pump.dart' show coreChanged;
import '../../support/text_boxes.dart' show addText, press;

const stride = 516 * 842 / 595 + 12;
const pen = 0xff204060;
const start = Offset(390, 300);
const side = Offset(250, 300);
final ring = find.byKey(const ValueKey('pdf-ink-ring'));

int pin({int pages = 4, bool stay = true, String name = 'book.pdf'}) {
  if (name == 'book.pdf') File('${folder.path}/PDFs/$name').writeAsBytesSync(heavyPdfBytes(pages));
  final id = add(link: name, pages: [(0, pages)]);
  expect(core.pinEmbed(id: id, shown: [300, 80, 540, 500], width: 540), isTrue);
  expect(core.setPdfLength(id: id, height: 12 + stride * pages), isTrue);
  core.keepPdfMarksInCanvas(id: id, stay: stay);
  return id;
}

Future<void> showBook(WidgetTester tester, {EraserMode mode = EraserMode.part, bool hints = false, bool plain = false}) =>
    open(tester, plain: plain, settings: DeviceSettings(canvasFolder: folder.path, penColor: pen, penWidth: 8, eraserMode: mode,
        penPopupShown: true, seenHints: const {'pinchExit'}), onSettings: hints ? (_) {} : null);

Future<void> stroke(WidgetTester tester, Offset a, Offset b) async {
  final pointer = await tester.startGesture(a, kind: PointerDeviceKind.mouse);
  await pointer.moveTo(b);
  await pointer.up();
  await tester.pump();
  await tester.pump();
}

Future<void> history(WidgetTester tester, {bool redo = false}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
  if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await wait(tester, 4);
}

int strokes() => core.debugSessionStats().strokeCount.toInt();

CanvasPainter painter(WidgetTester tester) => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((paint) => paint.painter).whereType<CanvasPainter>().single;

Future<Uint8List> pixels(WidgetTester tester) async => (await tester.runAsync(() async {
  final image = await captureImage(tester.element(find.byType(MaterialApp)));
  final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
  image.dispose();
  return Uint8List.fromList([for (var y = 285; y < 320; y++)
    ...data.sublist((1200 * y + 360) * 4, (1200 * y + 650) * 4)]);
}))!;

Future<int> addPhoto(WidgetTester tester) async {
  final bytes = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
  final ticket = core.beginAddImages(at: (580, 400));
  final intake = await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket)));
  return core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
}

Future<void> moveCard(WidgetTester tester, int image, double x) async {
  expect(core.resizePinnedEmbed(id: image, rect: [x, 266, 160, 214], commit: true), isTrue);
  coreChanged(tester);
  await wait(tester, 5);
}

void main() {
  setUpPdfWindows();

  for (final end in ['preview', 'cancel', 'erase']) {
    testWidgets('stylus clock PDF hold $end', (tester) async {
      final id = pin();
      await showBook(tester, mode: EraserMode.stroke);
      await wait(tester, 5);
      await stroke(tester, const Offset(440, 250), const Offset(440, 350));
      if (end == 'cancel') {
        await stroke(tester, const Offset(250, 230), const Offset(630, 370));
        expect(strokes(), 1);
      }
      final seed = core.pdfMarks(id: id).single.places;
      final pointer = await tester.createGesture(kind: PointerDeviceKind.stylus);
      await pointer.down(start, timeStamp: const Duration(milliseconds: 1000));
      await pointer.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
      await tester.pump();
      expect(ring, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      if (end == 'preview') {
        expect(ring, findsNothing);
      } else {
        await pointer.moveTo(const Offset(510, 300), timeStamp: const Duration(milliseconds: 1500));
        await tester.pump();
      }
      if (end == 'cancel') {
        expect(strokes(), 0);
        final pages = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
        final sweep = PdfColumnInk(id, pages.readingOf(id)!, null);
        expect(sweep.add(const PointerSample(pointer: 42, x: 394, y: 300, timeUs: 1016000)), isTrue);
        expect(sweep.removed, isEmpty);
        expect(sweep.add(const PointerSample(pointer: 42, x: 510, y: 300, timeUs: 1500000)), isTrue);
        expect(sweep.removed, hasLength(1));
      }
      if (end == 'erase') {
        await pointer.up(timeStamp: const Duration(milliseconds: 1516));
        await tester.pump();
        expect(core.pdfMarks(id: id), isEmpty);
        await history(tester);
      } else {
        await pointer.cancel(timeStamp: const Duration(milliseconds: 1516));
        await tester.pump();
      }
      expect(core.pdfMarks(id: id).single.places, seed);
      if (end == 'cancel') {
        expect(strokes(), 1);
        await history(tester);
        expect(core.pdfMarks(id: id).single.places, seed);
      }
      expect(strokes(), 0);
      await history(tester);
      expect(core.pdfMarks(id: id), isEmpty);
      await close(tester);
    });
  }

  for (final (highlighter, plain) in [(false, true), (true, true), (true, false)]) {
    testWidgets('live and lifted PDF pixels agree, highlighter $highlighter plain $plain', (tester) async {
      final id = pin();
      await showBook(tester, hints: true, plain: plain);
      if (highlighter) await tester.tap(find.byTooltip('Highlighter'));
      await wait(tester, 5);
      final pointer = await tester.startGesture(start);
      await tester.pump();
      expect(ring, findsOneWidget);
      final previous = painter(tester);
      await pointer.moveTo(const Offset(510, 310));
      await tester.pump();
      await pointer.moveTo(const Offset(620, 300));
      await tester.pump();
      expect(painter(tester).recording, same(previous.recording));
      expect(painter(tester).shouldRepaint(previous), isFalse);
      final live = await pixels(tester);
      await pointer.up();
      await tester.pump();
      expect(ring, findsNothing);
      final mark = core.pdfMarks(id: id).single;
      expect(mark.kind, highlighter ? core.PdfMarkKind.highlighter : core.PdfMarkKind.pen);
      final settings = DeviceSettings();
      expect(mark.color, highlighter ? settings.highlighterColor : pen);
      expect(mark.width * 516, closeTo(highlighter ? settings.highlighterWidth : 8, .001));
      await wait(tester, 4);
      final lifted = await pixels(tester);
      final differences = [for (var i = 0; i < live.length; i++) (live[i] - lifted[i]).abs()];
      if (plain) {
        expect(differences.where((delta) => delta != 0).length, 0);
      } else {
        expect(differences.where((delta) => delta > 32).length, lessThan(50));
      }
      expect(strokes(), 0);
      expect(find.byKey(const ValueKey('pdf-ink-hint')), findsOneWidget);
      await history(tester);
      expect(core.pdfMarks(id: id), isEmpty);
      await close(tester);
    });
  }

  for (final highlighter in [false, true]) {
    testWidgets('at twice the zoom the dock width and color agree at the eight pixel edge, highlighter $highlighter', (tester) async {
      final id = pin();
      core.zoomAt(x: 312, y: 300, factor: 2);
      await showBook(tester);
      if (highlighter) await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      await stroke(tester, start, const Offset(304, 300));
      final mark = core.pdfMarks(id: id).single;
      final pointer = await tester.startGesture(const Offset(230, 350), kind: PointerDeviceKind.mouse);
      await pointer.moveTo(const Offset(510, 350));
      await tester.pump();
      final frame = painter(tester).frame;
      final xy = frame.activeMesh.outlinePoints;
      final ys = [for (var i = 1; i < xy.length; i += 2) xy[i]];
      final width = (ys.reduce(math.max) - ys.reduce(math.min)) * frame.activeTransform!.scale;
      expect(mark.width * 1032, closeTo(width, .1));
      expect(mark.color, frame.activeStyle!.color);
      await pointer.up();
      await close(tester);
    });
  }

  testWidgets('raw pressure samples replay as the same canvas mesh on crossing the side', (tester) async {
    final id = pin();
    await showBook(tester);
    const points = [start, Offset(340, 325), Offset(305, 342), Offset(295, 348), Offset(250, 355)];
    const pressure = [.25, .75, .45, 1.0, .6];
    for (final (i, at) in points.indexed) {
      final time = Duration(milliseconds: 100 + i * 8);
      await tester.sendEventToBinding(i == 0
          ? PointerDownEvent(kind: PointerDeviceKind.stylus, pointer: 99, position: at, pressure: pressure[i], timeStamp: time)
          : PointerMoveEvent(kind: PointerDeviceKind.stylus, pointer: 99, position: at, pressure: pressure[i], timeStamp: time));
      await tester.pump();
      expect(ring, i <= 2 ? findsOneWidget : findsNothing);
    }
    final live = painter(tester).frame.activeMesh;
    await tester.sendEventToBinding(const PointerUpEvent(pointer: 99, kind: PointerDeviceKind.stylus, position: Offset(250, 355)));
    await tester.pump();
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    await history(tester);
    expect(strokes(), 0);
    await close(tester);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1200, height: 800, frameIntervalUs: BigInt.zero);
    await showBook(tester);
    for (final (i, at) in points.indexed) {
      final time = Duration(milliseconds: 100 + i * 8);
      await tester.sendEventToBinding(i == 0
          ? PointerDownEvent(kind: PointerDeviceKind.stylus, pointer: 98, position: at, pressure: pressure[i], timeStamp: time)
          : PointerMoveEvent(kind: PointerDeviceKind.stylus, pointer: 98, position: at, pressure: pressure[i], timeStamp: time));
      await tester.pump();
    }
    final bare = painter(tester).frame.activeMesh;
    expect(live.outlinePoints, isNotEmpty);
    expect(live.outlinePoints, bare.outlinePoints);
    expect(live.vertices, bare.vertices);
    await tester.sendEventToBinding(const PointerCancelEvent(pointer: 98, kind: PointerDeviceKind.stylus));
    await close(tester);
  });

  testWidgets('page crossings clip at the gap, undo once and mix with canvas strokes', (tester) async {
    final id = pin();
    core.pan(dx: 0, dy: -500);
    await showBook(tester);
    await stroke(tester, side, start);
    expect(strokes(), 1);
    await stroke(tester, const Offset(480, 280), const Offset(530, 580));
    final marks = core.pdfMarks(id: id);
    expect(marks.map((m) => m.page), [0, 1]);
    expect(marks.first.places.last, 1);
    expect(marks.last.places[1], 0);
    await history(tester);
    expect(core.pdfMarks(id: id), isEmpty);
    expect(strokes(), 1);
    await history(tester);
    expect(strokes(), 0);
    await history(tester, redo: true);
    await history(tester, redo: true);
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), hasLength(2));
    await close(tester);
  });

  for (final (column, stay) in [(true, true), (true, false), (false, true), (false, false)]) {
    testWidgets('higher cards shield PDF ink during a sweep, column $column stay $stay', (tester) async {
      final id = add(link: 'reading.pdf', pages: [(0, 4)]);
      expect(core.pinEmbed(id: id, shown: [300, 80, 540, 500], width: column ? 540 : 450), isTrue);
      if (column) expect(core.setPdfLength(id: id, height: 12 + stride * 4), isTrue);
      core.keepPdfMarksInCanvas(id: id, stay: stay);
      await open(tester, settings: DeviceSettings(canvasFolder: folder.path, penWidth: 8,
          defaultPdfTool: PdfTool.canvas, penPopupShown: true, seenHints: const {'pinchExit'}));
      if (!column) {
        await revealControl(tester, find.text('Use'));
        await tester.tap(find.text('Use'));
        await wait(tester, 4);
      }
      await stroke(tester, const Offset(506, 290), const Offset(506, 310));
      await stroke(tester, const Offset(580, 380), const Offset(580, 420));
      await stroke(tester, const Offset(440, 400), const Offset(560, 400));
      await stroke(tester, const Offset(690, 280), const Offset(690, 320));

      Future<List<double>> inkStarts() async {
        if (stay) return [for (final mark in core.pdfMarks(id: id)) mark.places.first];
        await wait(tester, 100);
        return [for (final mark in await marksIn(tester, 0)) (mark as PdfInkMark).strokes.first.first.x];
      }

      final all = (await inkStarts())..sort();
      expect(all, hasLength(4));
      final image = await addPhoto(tester);
      Future<void> sweep() async {
        final pointer = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
        await pointer.moveTo(const Offset(740, 300));
        await pointer.moveTo(const Offset(740, 400));
        await pointer.moveTo(const Offset(390, 400));
        await pointer.up();
        await wait(tester, 4);
      }

      await moveCard(tester, image, 500);
      await tester.tap(find.byTooltip('Eraser'));
      await tester.pump();
      await sweep();
      expect(await inkStarts(), unorderedEquals([all[1], all[2]]));
      await history(tester);
      expect(await inkStarts(), unorderedEquals(all));
      await moveCard(tester, image, 900);
      await sweep();
      expect(await inkStarts(), isEmpty);
      await history(tester);
      expect(await inkStarts(), unorderedEquals(all));
      await close(tester);
    });
  }

  testWidgets('only the width of the ink within reach decides whether it peeks past the edge', (tester) async {
    final id = pin();
    await showBook(tester);
    await stroke(tester, const Offset(506, 340), const Offset(506, 360));
    await stroke(tester, const Offset(503, 390), const Offset(503, 410));
    await stroke(tester, const Offset(440, 450), const Offset(560, 450));
    final before = core.pdfMarks(id: id);
    await moveCard(tester, await addPhoto(tester), 500);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    final pointer = await tester.startGesture(const Offset(511, 220), kind: PointerDeviceKind.mouse);
    await pointer.moveTo(const Offset(511, 410));
    await pointer.moveTo(const Offset(545, 470));
    await pointer.up();
    await tester.pump();
    final after = core.pdfMarks(id: id);
    expect(after.map((mark) => mark.places.first), [before.first.places.first, before.last.places.first]);
    await close(tester);
  });

  testWidgets('a gap between cards exposes ink but ink flush with the card edge stays covered', (tester) async {
    final id = pin();
    await showBook(tester);
    await stroke(tester, const Offset(656, 330), const Offset(656, 350));
    await stroke(tester, const Offset(600, 400), const Offset(730, 400));
    final flush = core.pdfMarks(id: id).first;
    await moveCard(tester, await addPhoto(tester), 500);
    await moveCard(tester, await addPhoto(tester), 664);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    await stroke(tester, const Offset(662, 220), const Offset(662, 470));
    expect(core.pdfMarks(id: id).single.places, flush.places);
    await close(tester);
  });

  testWidgets('a higher card shields a note but leaves the open end of a highlight erasable', (tester) async {
    final id = pin();
    expect(core.changePdfMarks(id: id, remove: [], add: [
      core.PdfMarkData(page: 0, kind: core.PdfMarkKind.note, places: Float32List.fromList([.5, .21]),
          color: pen, width: 0, text: 'Note'),
      core.PdfMarkData(page: 0, kind: core.PdfMarkKind.highlight, places: Float32List.fromList([.2, .2, .5, .25]),
          color: pen, width: 0, text: 'Words'),
    ]), isTrue);
    await showBook(tester);
    final image = await addPhoto(tester);
    await moveCard(tester, image, 500);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    await stroke(tester, start, const Offset(710, 300));
    expect(core.pdfMarks(id: id).single.kind, core.PdfMarkKind.note);
    await moveCard(tester, image, 900);
    await stroke(tester, start, const Offset(710, 300));
    expect(core.pdfMarks(id: id), isEmpty);
    await close(tester);
  });

  for (final mode in EraserMode.values) {
    testWidgets('page-start $mode erases both in one step and a side start only canvas', (tester) async {
      final id = pin();
      await showBook(tester, mode: mode);
      await stroke(tester, start, const Offset(600, 300));
      await stroke(tester, const Offset(250, 350), const Offset(600, 350));
      await tester.tap(find.byTooltip('Eraser'));
      await tester.pump();
      final pointer = await tester.startGesture(const Offset(480, 250), kind: PointerDeviceKind.mouse);
      await pointer.moveTo(const Offset(480, 400));
      await tester.pump();
      await pointer.cancel();
      await tester.pump();
      expect(core.pdfMarks(id: id), hasLength(1));
      expect(strokes(), 1);
      await stroke(tester, const Offset(480, 250), const Offset(480, 400));
      expect(core.pdfMarks(id: id), isEmpty);
      expect(strokes(), mode == EraserMode.part ? 2 : 0);
      await history(tester);
      expect(core.pdfMarks(id: id), hasLength(1));
      expect(strokes(), 1);
      await stroke(tester, const Offset(250, 240), const Offset(600, 420));
      expect(core.pdfMarks(id: id), hasLength(1));
      expect(strokes(), mode == EraserMode.part ? 2 : 0);
      await close(tester);
    });
  }

  testWidgets('a cancelled canvas stroke stays until one undo', (tester) async {
    final id = pin();
    await showBook(tester);
    final pointer = await tester.startGesture(side, kind: PointerDeviceKind.mouse);
    await pointer.moveTo(start);
    await tester.pump();
    await pointer.cancel();
    await tester.pump();
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    await history(tester);
    expect(strokes(), 0);
    expect(core.pdfEmbed(id: id)!.fullLength, isTrue);
    await close(tester);
  });

  testWidgets('cancel and a second finger discard ink on page 400 without a history entry', (tester) async {
    final id = pin(pages: 500);
    core.pan(dx: 0, dy: -399 * stride);
    await showBook(tester);
    final first = await tester.startGesture(start);
    await first.moveBy(const Offset(50, 0));
    await tester.pump();
    expect(ring, findsOneWidget);
    final second = await tester.startGesture(const Offset(600, 400));
    await tester.pump();
    await second.up();
    await first.up();
    final mouse = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await mouse.moveTo(side);
    await tester.pump();
    await mouse.cancel();
    await tester.pump();
    expect(strokes(), 0);
    expect(core.pdfMarks(id: id), isEmpty);
    await stroke(tester, start, const Offset(570, 330));
    expect(core.pdfMarks(id: id).single.page, 399);
    await history(tester);
    await history(tester);
    expect(core.pdfEmbed(id: id)!.fullLength, isFalse);
    await close(tester);
  });

  testWidgets('running off the first or last page turns the whole stroke into canvas ink', (tester) async {
    final id = pin(pages: 1);
    await showBook(tester);
    final first = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(ring, findsOneWidget);
    await first.moveTo(const Offset(440, 110));
    await first.up();
    await tester.pump();
    await wheel(tester, start, 300);
    await stroke(tester, start, const Offset(480, 680));
    expect(strokes(), 2);
    expect(core.pdfMarks(id: id), isEmpty);
    await close(tester);
  });

  testWidgets('file ink and canvas erasure share undo and redo', (tester) async {
    pin(stay: false, name: 'reading.pdf');
    await showBook(tester, mode: EraserMode.stroke);
    await stroke(tester, start, const Offset(600, 300));
    await stroke(tester, const Offset(250, 350), const Offset(600, 350));
    await wait(tester, 100);
    expect(await marksIn(tester, 0), hasLength(1));
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    await stroke(tester, const Offset(480, 250), const Offset(480, 400));
    await wait(tester, 100);
    expect(await marksIn(tester, 0), isEmpty);
    expect(strokes(), 0);
    expect(core.takeBackDot(x: 480, y: 350), isFalse);
    await history(tester);
    await wait(tester, 100);
    expect(await marksIn(tester, 0), hasLength(1));
    expect(strokes(), 1);
    await history(tester, redo: true);
    await close(tester);
    expect(await marksIn(tester, 0), isEmpty);
    expect(strokes(), 0);
  });

  testWidgets('the pen writes over a box, edits on double click and resumes on paper after clicking away', (tester) async {
    final id = pin();
    addText('A text box over a page', at: const Offset(430, 280));
    await showBook(tester);
    const at = Offset(490, 295);
    await press(tester, at, to: at + const Offset(80, 0));
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    await press(tester, at, times: 2);
    expect(find.byType(TextField), findsOneWidget);
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    const away = Offset(500, 460);
    await press(tester, away);
    expect(find.byType(TextField), findsNothing);
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    await press(tester, away, to: away + const Offset(100, 20));
    expect(core.pdfMarks(id: id), hasLength(1));
    expect(strokes(), 1);
    await close(tester);
  });

  testWidgets('the pill controls before and after scrolling and contents take the press before the pen', (tester) async {
    final id = pin();
    await showBook(tester);
    for (final scroll in [false, true]) {
      if (scroll) await wheel(tester, start, 400);
      await openPill(tester, id);
      expect(gripOf(id), findsOneWidget);
      await press(tester, tester.getCenter(find.byTooltip('Contents and marks')));
      await press(tester, tester.getCenter(find.text('Marks')));
      await press(tester, tester.getCenter(find.text('Contents')));
      await press(tester, tester.getCenter(find.byTooltip('Hide contents and marks')));
      expect(core.pdfMarks(id: id), isEmpty);
      expect(strokes(), 0);
    }
    await close(tester);
  });

  testWidgets('a picture above a page keeps the stroke on the canvas', (tester) async {
    final id = pin();
    final bytes = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    final ticket = core.beginAddImages(at: (480, 300));
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket)));
    core.addImages(ticket: ticket, items: [intake!.item!]);
    await showBook(tester);
    await stroke(tester, const Offset(480, 300), const Offset(710, 360));
    expect(strokes(), 1);
    expect(core.pdfMarks(id: id), isEmpty);
    await close(tester);
  });

  testWidgets('a read-only PDF gets canvas ink and a message', (tester) async {
    final id = pin(stay: false);
    final path = '${folder.path}/PDFs/book.pdf';
    if (!Platform.isWindows) Process.runSync('chmod', ['444', path]);
    await showBook(tester);
    await stroke(tester, start, const Offset(600, 340));
    expect(strokes(), 1);
    expect(find.textContaining('read-only'), findsOneWidget);
    expect(core.pdfMarks(id: id), isEmpty);
    await close(tester);
  }, skip: Platform.isWindows);

  testWidgets('locked pages leave the pen on the canvas', (tester) async {
    File('test/fixtures/pdf/locked_aes.pdf').copySync('${folder.path}/PDFs/locked.pdf');
    pin(pages: 1, name: 'locked.pdf', stay: false);
    await showBook(tester);
    await stroke(tester, start, const Offset(600, 340));
    expect(strokes(), 1);
    expect(find.textContaining('locked with a password'), findsOneWidget);
    await close(tester);
  });
}
