import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';

void main() {
  setUpPdfWindows();

  testWidgets('the first drag selects in one pinned PDF and the first click after leaving focuses the other', (tester) async {
    final left = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: left, shown: [140, 130, 420, 430]), isTrue);
    final right = add(pages: [(0, 5)]);
    expect(core.pinEmbed(id: right, shown: [620, 130, 420, 430]), isTrue);
    await open(tester);

    expect(find.byType(PdfPagesView), findsNWidgets(2));
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final first = pdfs.readingOf(left)!;
    final second = pdfs.readingOf(right)!;
    expect(pdfs.focused, isNull);
    expect(first.focus.hasFocus, isFalse);
    expect(second.focus.hasFocus, isFalse);

    await selectSome(tester, tester.getRect(find.byKey(first.viewKey)));
    expect(first.focus.hasFocus, isTrue);
    expect(second.focus.hasFocus, isFalse);
    expect(pdfs.picked, same(first));
    final selection = first.pickedTexts.single;
    expect(selection.page, 2);
    expect(selection.text, isNotEmpty);
    expect(second.picker.isEmpty, isTrue);

    await click(tester, const Offset(1130, 600));
    expect(pdfs.focused, isNull);
    expect(first.focus.hasFocus, isFalse);
    expect(second.focus.hasFocus, isFalse);
    expect(pdfs.picked, isNull);

    await click(tester, tester.getCenter(find.byKey(second.viewKey)));
    expect(pdfs.focused, right);
    expect(first.focus.hasFocus, isFalse);
    expect(second.focus.hasFocus, isTrue);
    expect(pdfs.picked, isNull);
    expect(second.page, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pump();
    expect(second.page, 4);
    expect(first.page, 2);
    await close(tester);
  });

  testWidgets('memory pressure releases offscreen PDF images but keeps the page, note and contents panel', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.keepPdfMarksInCanvas(id: id, stay: true), isTrue);
    await open(tester);
    PinnedEmbeds pinned() => tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds));
    final pdfs = pinned().inUse.pdfs;
    final center = tester.getCenter(find.byType(PdfPagesView));
    await click(tester, center);
    expect(pdfs.focused, id);
    await wheel(tester, center, 690);
    final reading = pdfs.readingOf(id)!;
    await pumpWork(tester, () => reading.drawn && reading.page == 3);
    final rasters = reading.pdf.rasters!;
    reading.marking.addNoteAt((index: 1, x: .7, y: .3));
    await wait(tester, 3);
    final note = find.byKey(const ValueKey('pdf-note'));
    await tester.enterText(note, 'Resume here');
    tester.binding.handleMemoryPressure();
    await tester.pump();
    expect(rasters.shownBytes, greaterThan(0));
    expect(tester.widget<TextField>(note).controller!.text, 'Resume here');
    await tester.tap(find.text('Done'));
    await wait(tester, 3);
    expect(reading.marking.note, isNull);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await click(tester, const Offset(1050, 500));
    expect(pdfs.focused, isNull);
    expect(find.byType(PdfPanel), findsOneWidget);
    final place = reading.place;

    Future<void> pan(double dx) async {
      core.pan(dx: dx, dy: 0);
      pdfs.frames.changed(FrameReason.view);
      await wait(tester);
    }

    await pan(3000);
    expect(pinned().embeds, isEmpty);
    tester.binding.handleMemoryPressure();
    await wait(tester);
    final parked = (rasters.shownBytes, rasters.bytes);

    await pan(-3000);
    await pumpWork(tester, () => pdfs.readingOf(id)?.drawn == true);
    final reopened = pdfs.readingOf(id)!;
    expect(reopened.page, 3);
    expect(reopened.place, place);
    expect(reopened.pdf.rasters!.shownBytes, greaterThan(0));
    expect(find.byType(PdfPanel), findsOneWidget);
    expect(pdfs.focused, isNull);
    final saved = core.pdfMarks(id: id).single;
    expect((saved.page, saved.kind, saved.text), (3, core.PdfMarkKind.note, 'Resume here'));
    await close(tester);
    expect(parked, (0, 0), reason: 'the offscreen reader had no live note or visible pages during memory pressure');
  });

  testWidgets('panning away mid-note saves one undo through memory pressure and return', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    expect(core.keepPdfMarksInCanvas(id: id, stay: true), isTrue);
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final before = core.debugSessionStats().undoLen;
    await selectSome(tester, tester.getRect(find.byType(PdfPagesView)));
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 3);
    final note = find.byKey(const ValueKey('pdf-note'));
    await tester.enterText(note, 'Keep this draft');
    expect(core.pdfMarks(id: id), isEmpty);
    expect(core.debugSessionStats().undoLen, before);
    final rasters = pdfs.readingOf(id)!.pdf.rasters!;
    expect(rasters.shownBytes, greaterThan(0));

    core.pan(dx: 0, dy: -1600);
    pdfs.frames.changed(FrameReason.view);
    await wait(tester);
    expect(tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).embeds, isEmpty);
    expect(note, findsNothing);
    expect(core.debugSessionStats().undoLen, before + BigInt.one);
    expect(core.pdfMarks(id: id).single.text, 'Keep this draft');
    tester.binding.handleMemoryPressure();
    await wait(tester);
    expect(rasters.shownBytes, 0);

    core.pan(dx: 0, dy: 1600);
    pdfs.frames.changed(FrameReason.view);
    await pumpWork(tester, () => pdfs.readingOf(id)?.drawn == true);
    final reopened = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
    expect(reopened.marking.allMarks().single.page, 2);
    expect(note, findsNothing);
    final saved = core.pdfMarks(id: id).single;
    expect((saved.page, saved.kind, saved.text), (2, core.PdfMarkKind.note, 'Keep this draft'));
    expect(core.debugSessionStats().undoLen, before + BigInt.one);
    await undo(tester);
    expect(core.pdfMarks(id: id), isEmpty);
    expect(core.debugSessionStats().undoLen, before);
    await close(tester);
  });
}
