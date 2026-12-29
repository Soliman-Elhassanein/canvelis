import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show pageRect;
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

core.FrameOut _frame() => core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);

({int lower, int upper, Offset point}) _overlap({required bool sameSheet}) {
  core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
  _frame();
  core.addPage(afterActive: true);
  core.jumpToPage(index: 0, fitMode: 1);
  core.pan(dx: 0, dy: desktop.height / 2 - pageRect(_frame().pages.first).bottom);
  final sheet = pageRect(_frame().pages.first);
  final lower = add(link: 'reading.pdf', pages: [(2, 7)]);
  final upper = add();
  expect(core.pinEmbed(id: lower, shown: [300, sheet.bottom - 300, 540, 500]), isTrue);
  expect(core.pinEmbed(id: upper, shown: [480, sheet.bottom - (sameSheet ? 300 : 200), 540, 500]), isTrue);
  expect(core.keepPdfMarksInCanvas(id: lower, stay: true), isTrue);
  expect(core.keepPdfMarksInCanvas(id: upper, stay: true), isTrue);
  final frame = _frame();
  final point = sheet.bottomCenter - const Offset(40, 60);
  expect(frame.pinned.map((e) => e.id), [lower, upper]);
  expect(frame.pinned.every((e) => e.card.contains(point)), isTrue);
  expect(frame.pages.first.pinnedEmbeds.any((e) => e.id == upper), sameSheet);
  return (lower: lower, upper: upper, point: point);
}

Future<({int origin, int edge})> _notePixels(WidgetTester tester, Offset origin, Offset edge) async {
  final result = await tester.runAsync(() async {
    final image = await captureImage(tester.element(find.byType(MaterialApp)));
    try {
      final pixels = (await image.toByteData())!;
      int orange(Rect area) {
        var count = 0;
        for (var y = area.top.round(); y < area.bottom.round(); y++) {
          for (var x = area.left.round(); x < area.right.round(); x++) {
            final i = 4 * (y * image.width + x);
            final r = pixels.getUint8(i);
            final g = pixels.getUint8(i + 1);
            final b = pixels.getUint8(i + 2);
            if (r - g > 8 && g - b > 20) count++;
          }
        }
        return count;
      }
      return (
        origin: orange(Rect.fromCenter(center: origin, width: 24, height: 24)),
        edge: orange(Rect.fromLTRB(edge.dx - 12, edge.dy - 6, edge.dx + 12, edge.dy)),
      );
    } finally {
      image.dispose();
    }
  });
  return result!;
}

void main() {
  setUpPdfWindows();

  for (final scale in [1.0, .75]) {
    for (final fraction in [0.0, .4, .6]) {
      testWidgets('a clipped note must paint on the sheet at scale $scale and scroll fraction $fraction', (tester) async {
        final (:lower, :upper, :point) = _overlap(sameSheet: false);
        await open(tester, size: desktop * scale, uiScale: scale);
        final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
        final reading = pdfs.readingOf(lower)!;
        final view = reading.viewKey.currentContext!.findRenderObject()! as RenderBox;
        final sheet = pageRect(_frame().pages.first);
        final edge = view.globalToLocal(Offset(point.dx - 110, sheet.bottom) * scale);
        final scroll = reading.scroll!;
        final page = scroll.layout.pages.first;
        final width = reading.pdf.contents!.sizes[page].width;
        reading.zoomAt(Offset.zero, width / scroll.spot(0).width);
        final ratio = reading.pixelRatio;
        final topPx = scroll.spot(0).top * ratio;
        reading.scrollBy(0, (topPx - topPx.floor() + 2 + fraction) / ratio);
        await wait(tester);
        final spot = scroll.spot(0);
        expect(spot.width, closeTo(width, .0001));
        expect(spot.top * ratio, closeTo(topPx.floor() - 2 - fraction, .0001));
        final origin = edge - const Offset(30, 90);
        final place = reading.placeOn(origin)!;
        expect(reading.placeOn(edge + const Offset(0, 40))!.index, place.index);
        final originPx = view.localToGlobal(origin);
        final edgePx = view.localToGlobal(edge);
        final empty = await _notePixels(tester, originPx, edgePx);
        final marking = reading.marking;
        marking.addNoteAt(place);
        marking.closeNote('On sheet one');
        await wait(tester, 3);
        final original = core.pdfMarks(id: lower).single;
        final before = await _notePixels(tester, originPx, edgePx);
        expect(before.origin, greaterThan(empty.origin));
        expect(before.edge, empty.edge);
        double top(core.PdfMarkData mark) => spot.top + mark.places.last * spot.height;
        final grab = view.localToGlobal(Offset(origin.dx, top(original) - 5));
        for (final inset in [1.0, 5.0, 6.0, if (fraction != 0) 6.6, 9.0]) {
          final drag = await tester.startGesture(grab, kind: PointerDeviceKind.mouse);
          expect(marking.notePointer, isNotNull);
          await drag.moveTo(view.localToGlobal(edge - Offset(0, inset)));
          await drag.up();
          await wait(tester, 3);
          expect(marking.notePointer, isNull);
          expect(marking.dragging, isFalse);
          expect(core.pdfMarks(id: upper), isEmpty);
          final saved = core.pdfMarks(id: lower).single;
          expect(saved.text, original.text);
          final after = await _notePixels(tester, originPx, edgePx);
          final visible = inset == 9 || inset == 6.6 && fraction == .6;
          if (visible) {
            expect(saved.places.first, greaterThan(original.places.first));
            expect(top(saved), closeTo(edge.dy + 5 - inset, .0001));
            expect(after.origin, empty.origin);
            expect(after.edge, greaterThan(empty.edge), reason: 'missing glyph at inset $inset');
            break;
          }
          expect(saved.places, original.places, reason: 'no glyph should fit at inset $inset');
          expect(after, before);
        }
        await close(tester);
      });
    }

    testWidgets('a pinned note cancels on exit, release outside or cancellation and can be retried at scale $scale', (tester) async {
      final (:lower, :upper, :point) = _overlap(sameSheet: false);
      await open(tester, size: desktop * scale, uiScale: scale);
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final reading = pdfs.readingOf(lower)!;
      final view = reading.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final start = point - const Offset(140, 0);
      final inside = start + const Offset(30, 0);
      final edge = start + const Offset(0, 60);
      final outside = start + const Offset(0, 160);
      final frame = _frame();
      expect(pageRect(frame.pages.first).bottom, edge.dy);
      expect(pageRect(frame.pages.last).contains(outside), isTrue);
      expect(frame.pinned.singleWhere((e) => e.id == lower).card.contains(outside), isTrue);
      expect(reading.placeOn(view.globalToLocal(outside * scale)), isNotNull);
      final marking = reading.marking;
      marking.addNoteAt(reading.placeOn(view.globalToLocal(start * scale))!);
      marking.closeNote('On sheet one');
      await wait(tester, 3);
      final original = core.pdfMarks(id: lower).single;
      final mouse = TestPointer(42, PointerDeviceKind.mouse);
      for (final action in ['outside', 'edge', 'outside up', 'reentry', 'cancel', 'retry']) {
        await tester.sendEventToBinding(mouse.down(start * scale));
        await tester.sendEventToBinding(mouse.move(inside * scale));
        expect(marking.dragging, isTrue, reason: action);
        if (action == 'outside' || action == 'reentry') await tester.sendEventToBinding(mouse.move(outside * scale));
        if (action == 'edge') await tester.sendEventToBinding(mouse.move(edge * scale));
        if (action == 'reentry') await tester.sendEventToBinding(mouse.move(inside * scale));
        if (action == 'cancel') {
          await tester.sendEventToBinding(mouse.cancel());
        } else if (action == 'outside up') {
          await tester.sendEventToBinding(mouse.up().copyWith(position: outside * scale));
        } else {
          await tester.sendEventToBinding(mouse.up());
        }
        await wait(tester, 3);
        expect(marking.notePointer, isNull, reason: action);
        expect(marking.dragging, isFalse, reason: action);
        expect(core.pdfMarks(id: upper), isEmpty);
        final saved = core.pdfMarks(id: lower).single;
        expect(saved.text, original.text);
        if (action == 'retry') {
          expect(saved.places.first, greaterThan(original.places.first));
          expect(saved.places.last, closeTo(original.places.last, .0001));
        } else {
          expect(saved.places, original.places, reason: action);
        }
      }
      await close(tester);
    });

    testWidgets('a stylus stops at the last visible PDF sample even on reentry at scale $scale', (tester) async {
      final (:lower, :upper, :point) = _overlap(sameSheet: false);
      await open(tester, size: desktop * scale, uiScale: scale, pdfTool: PdfTool.pen);
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final reading = pdfs.readingOf(lower)!;
      final view = reading.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final start = point - const Offset(140, 0);
      final inside = start + const Offset(0, 30);
      final edge = start + const Offset(0, 60);
      final outside = start + const Offset(0, 160);
      final frame = _frame();
      expect(pageRect(frame.pages.first).bottom, edge.dy);
      expect(pageRect(frame.pages.last).contains(outside), isTrue);
      expect(frame.pinned.singleWhere((e) => e.id == lower).card.contains(outside), isTrue);
      final first = reading.placeOn(view.globalToLocal(start * scale))!;
      final last = reading.placeOn(view.globalToLocal(inside * scale))!;
      final hidden = reading.placeOn(view.globalToLocal(outside * scale))!;
      expect(hidden.index, last.index);
      expect(hidden.y, greaterThan(last.y));
      var count = 0;
      for (final action in ['cancel', 'outside', 'edge', 'reentry']) {
        final pen = await tester.startGesture(start * scale, kind: PointerDeviceKind.stylus);
        await pen.moveTo(inside * scale);
        await pen.moveTo((action == 'edge' ? edge : outside) * scale);
        if (action == 'reentry') await pen.moveTo((start + const Offset(30, 0)) * scale);
        if (action == 'cancel') {
          await pen.cancel();
        } else {
          await pen.up();
          count++;
        }
        await wait(tester, 3);
        expect(core.pdfMarks(id: upper), isEmpty);
        final marks = core.pdfMarks(id: lower);
        expect(marks, hasLength(count), reason: action);
        for (final mark in marks) {
          expect(mark.kind, core.PdfMarkKind.pen);
          expect(mark.places, [
            closeTo(first.x, .0001), closeTo(first.y, .0001),
            closeTo(last.x, .0001), closeTo(last.y, .0001),
          ], reason: action);
        }
      }
      await close(tester);
    });
  }

  for (final sameSheet in [false, true]) {
    testWidgets('a higher PDF shields ink only on its own sheet, same sheet $sameSheet', (tester) async {
      final (:lower, :point, :upper) = _overlap(sameSheet: sameSheet);
      await open(tester, pdfTool: PdfTool.eraser);
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final reading = pdfs.readingOf(lower)!;
      final view = reading.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final marking = reading.marking;
      void mark(Offset at) {
        final local = view.globalToLocal(at);
        expect(marking.startStroke(local, (color: 0xff204060, width: 4, highlighter: false)), isTrue);
        marking.moveStroke(local + const Offset(0, 6));
        marking.endStroke();
      }
      final start = point - const Offset(140, 0);
      expect(_frame().pinned.singleWhere((e) => e.id == upper).card.contains(start), isFalse);
      mark(start);
      mark(point);
      final behind = point + const Offset(0, 160);
      if (!sameSheet) {
        expect(pageRect(_frame().pages.last).contains(behind), isTrue);
        mark(behind);
      }
      await wait(tester, 3);
      final before = core.pdfMarks(id: lower);
      expect(before, hasLength(sameSheet ? 2 : 3));
      final eraser = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
      await eraser.moveTo(point);
      if (!sameSheet) await eraser.moveTo(behind);
      await eraser.up();
      await wait(tester, 3);
      expect(pdfs.focused, lower);
      expect(core.pdfMarks(id: lower).single.places, before.last.places);
      await close(tester);
    });
  }

  testWidgets('a press through clipped PDF overflow keeps its draft until a visible page press', (tester) async {
    final (:lower, :upper, :point) = _overlap(sameSheet: false);
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final reading = pdfs.readingOf(upper)!;
    final view = reading.viewKey.currentContext!.findRenderObject()! as RenderBox;
    final visible = pageRect(_frame().pages.last).topCenter + const Offset(0, 80);
    final marker = visible + const Offset(160, 0);
    await click(tester, marker);
    expect(pdfs.focused, upper);
    reading.marking.addNoteAt(reading.placeOn(view.globalToLocal(marker))!);
    await wait(tester, 3);
    final field = find.byKey(const ValueKey('pdf-note'));
    await tester.enterText(field, 'Draft');
    await tester.pump();
    await click(tester, point);
    expect(pdfs.focused, lower);
    expect(tester.widget<TextField>(field).controller!.text, 'Draft');
    expect(core.pdfMarks(id: upper), isEmpty);
    await click(tester, visible);
    expect(pdfs.focused, upper);
    expect(field, findsNothing);
    expect(core.pdfMarks(id: upper).single.text, 'Draft');
    await close(tester);
  });
}
