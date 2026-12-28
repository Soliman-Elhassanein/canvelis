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

void main() {
  setUpPdfWindows();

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
