import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pdf_search_bar.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/app_scale.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';

void main() {
  setUpPdfWindows();

  testWidgets('a pinned panel keeps its width and zooming out releases the PDF', (tester) async {
    final id = add();
    expect(core.pinEmbed(id: id, shown: [280, 100, 540, 500]), isTrue);
    await open(tester);
    core.zoomAt(x: 280, y: 149, factor: 2);
    coreChanged(tester);
    await wait(tester, 5);
    await revealControl(tester, find.byTooltip('Contents and marks'));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    final panel = find.byType(PdfPanel);
    expect(tester.getRect(panel).width, closeTo(250, .1));
    core.zoomAt(x: 280, y: 149, factor: .05);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.text('Done'), findsNothing);
    expect(panel, findsNothing);
    expect(gripOf(id), findsNothing);
    await close(tester);
  });

  testWidgets('window search tracks a pan on the first frame and leaves a match clear', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 100, 540, 500]), isTrue);
    await open(tester);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester);
    final bar = find.byType(PdfSearchBar);
    expect(tester.getRect(bar), const Rect.fromLTWH(502, 157, 330, 48));
    core.pan(dx: -75, dy: 50);
    coreChanged(tester);
    await tester.pump();
    expect(tester.getRect(bar), const Rect.fromLTWH(427, 207, 330, 48));
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'evict');
    final reading = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.readingOf(id)!;
    await pumpWork(tester, () => reading.finder!.current != null);
    await wait(tester, 3);
    final finder = reading.finder!;
    final hit = finder.matches[finder.current!];
    final sheet = reading.scroll!.spot(reading.scroll!.layout.indexOf(hit.page)!);
    final rect = Rect.fromLTWH(sheet.left, sheet.top, sheet.width, sheet.height).translate(225, 199);
    expect(tester.getRect(bar).overlaps(pdfPartRect(hit.lines.first, rect)), isFalse);
    await close(tester);
  });

  testWidgets('search survives a keyboard and pan, closes on zoom and fits when reopened on a narrow phone', (tester) async {
    const size = Size(375, 812);
    core.frame(width: 300, height: 649.6, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [8, 110, 284, 420]), isTrue);
    expect(core.setPdfLength(id: id, height: 2400), isTrue);
    await open(tester, size: size, uiScale: 1.5);
    await revealControl(tester, find.byTooltip('Search'));
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 5);
    final search = find.byType(PdfSearchBar);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    var zoom = 1.0;
    for (final factor in [1.0, .4, 7.5]) {
      zoom *= factor;
      core.zoomAt(x: 150, y: 180, factor: factor);
      core.pan(dx: -10, dy: -160);
      coreChanged(tester);
      await wait(tester, 4);
      if (factor != 1.0) {
        expect(search, findsNothing);
        tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.readingOf(id)!.find();
        await wait(tester, 4);
      }
      final focus = tester.widget<PdfSearchBar>(search).focus;
      final rect = tester.getRect(search);
      expect(rect.height, closeTo(48 * 1.25 * (284 * zoom / 346).clamp(0, 1), .01));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(size.width));
      expect(rect.top, greaterThanOrEqualTo(70));
      expect(rect.bottom, lessThanOrEqualTo(512));
      expect(focus.hasFocus, isTrue);
    }
    await close(tester);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    for (final requested in [.75, 1.0, 1.5]) {
      testWidgets('pinned and column controls follow app scale $requested at $width', (tester) async {
        final scale = effectiveUiScale(requested, width, 900);
        final size = Size(width, 900);
        final view = size / scale;
        core.frame(width: view.width, height: view.height, frameIntervalUs: BigInt.zero);
        final id = add();
        expect(core.pinEmbed(id: id, shown: [12, 100, 540, 500]), isTrue);
        await open(tester, size: size, uiScale: requested);
        Future<void> update() async {
          coreChanged(tester);
          await wait(tester, 3);
        }
        for (final column in [false, true]) {
          if (column) {
            expect(core.setPdfLength(id: id, height: 3700), isTrue);
            await update();
          }
          var zoom = 1.0;
          final limit = column ? 8 * embedBarHeight / 688 : 320 / 540;
          var previous = double.infinity;
          for (final next in [3.0, 1.0, limit + .0001, limit - .0001, .4, .16]) {
            core.zoomAt(x: 12, y: 149, factor: next / zoom);
            zoom = next;
            await update();
            await settlePill(tester);
            final rect = tester.getRect(faceOf(id));
            expect(rect.height, lessThanOrEqualTo(5 * scale + .01));
            expect(rect.height, lessThanOrEqualTo(previous + .001));
            previous = rect.height;
            expect(rect.width, closeTo(rect.height * 8, .1));
          }
          core.zoomAt(x: 12, y: 149, factor: 1 / zoom);
          await update();
        }
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(Offset(160, 220) * scale);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await wait(tester, 6);
        await mouse.removePointer();
        final search = find.byType(PdfSearchBar);
        final before = tester.getRect(search);
        expect(before.height, closeTo(48 * scale, .01));
        expect(before.top, closeTo(169 * scale, 1));
        if (view.width > 650) expect(before.right, closeTo(532 * scale, 1));
        if (width == 375) {
          tester.view.viewInsets = const FakeViewPadding(bottom: 280);
          await update();
        }
        core.pan(dx: 0, dy: -830);
        await update();
        expect(pillOf(id), findsOneWidget);
        final after = tester.getRect(search);
        expect(after.top, greaterThanOrEqualTo(56 * scale));
        expect(after.bottom, lessThan(size.height - tester.view.viewInsets.bottom));
        expect(after.left, greaterThanOrEqualTo(0));
        expect(after.right, lessThanOrEqualTo(width));
        expect(tester.widget<PdfSearchBar>(search).focus.hasFocus, isTrue);
        const limit = 3 * 242 / 688;
        var zoom = 1.0;
        for (final next in [limit + .0001, limit - .0001, .4, .16]) {
          core.zoomAt(x: 12, y: 0, factor: next / zoom);
          zoom = next;
          await update();
          expect(search, findsNothing);
          await pillAction(tester, id, 'Search');
          expect(tester.getRect(search).height, closeTo(48 * scale * (540 * next / 346).clamp(0, 1), .01));
          expect(tester.getRect(pillOf(id)).top, greaterThanOrEqualTo(0));
        }
        await close(tester);
      });
    }
  }
}
