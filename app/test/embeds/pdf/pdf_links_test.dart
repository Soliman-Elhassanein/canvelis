import 'dart:io';

import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/settings.dart' show PdfTool;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

void _linkPage() {
  final book = file();
  final start = book.lengthSync();
  const page = '''9 0 obj
<</Type/Page/Parent 2 0 R/MediaBox[0 0 440 600]/Contents 8 0 R/Resources<</Font<</F1 3 0 R>>>>/Annots[
<</Subtype/Link/Rect[20 475 400 565]/Dest[15 0 R /Fit]>>
<</Subtype/Link/Rect[20 420 400 460]/A<</S/URI/URI(https://example.org/path)>>>>
<</Subtype/Link/Rect[20 360 400 400]/A<</S/URI/URI(file:///private)>>>>
<</Subtype/Link/Rect[20 300 400 340]/A<</S/URI/URI(mailto:test@example.org)>>>>
<</Subtype/Link/Rect[20 190 400 220]/A<</S/GoTo/D[17 0 R /Fit]>>>>
<</Subtype/Link/Rect[20 240 400 280]/A<</S/URI/URI(http://example.org/)>>>>
]>>
endobj
''';
  book.writeAsStringSync('''${page}xref
9 1
${start.toString().padLeft(10, '0')} 00000 n\r
trailer
<</Size 35/Root 1 0 R/Prev 6823>>
startxref
${start + page.length}
%%EOF
''', mode: FileMode.append);
}

void main() {
  setUpPdfWindows();

  testWidgets('Hand follows a column link without moving the saved window', (tester) async {
    _linkPage();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 80, 540, 500], width: 540), isTrue);
    expect(core.setPdfLength(id: id, height: 12 + 7 * (516 * 600 / 440 + 12)), isTrue);
    await open(tester);
    await tester.tap(find.byTooltip('Hand'));
    await tester.pump();
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final r = pdfs.readingOf(id)!;
    final target = r.visibleLinks.singleWhere((hit) => hit.link.page == 5);
    await click(tester, r.columnView!.topLeft + target.rect.center);
    expect(r.page, 5);
    expect(pdfs.inUse(id), isFalse);
    expect(core.pdfEmbed(id: id)!.page, 2);
    await close(tester);
  });

  testWidgets('a pinned page follows a GoTo action after scrolling', (tester) async {
    _linkPage();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await open(tester);
    final view = find.byType(PdfPagesView);
    expect(view, findsOneWidget);
    final reading = tester.widget<PdfPagesView>(view).reading;
    expect(reading.focus.hasFocus, isFalse);
    reading.scrollBy(0, 240);
    await wait(tester);
    final target = reading.visibleLinks.singleWhere((hit) => hit.link.page == 6);
    await click(tester, tester.getTopLeft(view) + target.rect.center);
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 6);
    await close(tester);
  });

  testWidgets('only web and mail links survive alongside internal destinations', (tester) async {
    _linkPage();
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final reading = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
    final links = reading.pdf.links[2]!;
    expect(links.map((link) => link.address?.toString()), [null, 'https://example.org/path', 'mailto:test@example.org', null, 'http://example.org/']);
    expect(links.first.page, 5);
    await close(tester);
  });

  testWidgets('PDF Hand follows a link on tap but not after dragging back to it', (tester) async {
    _linkPage();
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester, pdfTool: PdfTool.hand);
    final view = find.byType(PdfPagesView);
    final reading = tester.widget<PdfPagesView>(view).reading;
    final at = tester.getTopLeft(view) + reading.visibleLinks.singleWhere((hit) => hit.link.page == 5).rect.center;
    final cancelled = await tester.startGesture(at, kind: PointerDeviceKind.touch);
    await cancelled.cancel();
    await tester.pump();
    expect(reading.page, 2);
    final drag = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(60, 0));
    await drag.moveTo(at);
    await drag.up();
    await wait(tester);
    expect(reading.page, 2);
    await click(tester, at);
    await wait(tester);
    expect(reading.page, 5);
    await close(tester);
  });

  testWidgets('a stroke across a link marks the page without following it', (tester) async {
    _linkPage();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    core.keepPdfMarksInCanvas(id: id, stay: true);
    await open(tester, pdfTool: PdfTool.pen);
    final view = find.byType(PdfPagesView);
    await tester.dragFrom(tester.getTopLeft(view) + const Offset(90, 80), const Offset(215, 20), kind: PointerDeviceKind.mouse);
    await wait(tester);
    expect(tester.widget<PdfPagesView>(view).reading.marking.allMarks(), hasLength(1));
    expect(core.pdfEmbed(id: id)!.page, 2);
    await close(tester);
  });

  testWidgets('a page link has a hand cursor, allows text selection and jumps on click', (tester) async {
    _linkPage();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final view = find.byType(PdfPagesView);
    final point = tester.getTopLeft(view) + const Offset(90, 80);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: point);
    await tester.pump();
    expect(tester.binding.mouseTracker.debugDeviceActiveCursor(1), SystemMouseCursors.click);
    await mouse.removePointer();
    await tester.dragFrom(point, const Offset(215, 20), kind: PointerDeviceKind.mouse);
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-popup')), findsOneWidget);
    expect(core.pdfEmbed(id: id)!.page, 2);
    await click(tester, point);
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 5);
    await close(tester);
  });
}
