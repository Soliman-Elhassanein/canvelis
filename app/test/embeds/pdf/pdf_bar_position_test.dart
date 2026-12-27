import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/pdf_panel.dart';
import 'package:canvelis/embeds/pdf_reading.dart';
import 'package:canvelis/embeds/pdf_search_bar.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/app_scale.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pump.dart';

void main() {
  setUpPdfWindows();

  testWidgets('a pinned panel keeps its width and Done stays available on a tiny page', (tester) async {
    final id = add();
    expect(core.pinEmbed(id: id, shown: [280, 100, 540, 500]), isTrue);
    await open(tester);
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    final panel = find.byType(PdfPanel);
    expect(tester.getRect(panel).width, closeTo(250, .1));
    core.zoomAt(x: 280, y: 149, factor: 2);
    coreChanged(tester);
    await wait(tester, 5);
    expect(tester.getRect(panel).width, closeTo(250, .1));
    await tester.tap(find.byTooltip('Hide contents and marks'));
    await wait(tester, 2);
    core.zoomAt(x: 280, y: 149, factor: .05);
    coreChanged(tester);
    await wait(tester, 4);
    expect(find.text('Done'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await wait(tester);
    expect(find.byKey(ValueKey('pinned-bar-$id')), findsNothing);
    await close(tester);
  });

  testWidgets('window search tracks a pan on the first frame and leaves a match clear', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 100, 540, 500]), isTrue);
    await open(tester);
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

  testWidgets('search survives a keyboard, page change and zoom on a narrow phone', (tester) async {
    const size = Size(375, 812);
    core.frame(width: 300, height: 649.6, frameIntervalUs: BigInt.zero);
    final id = add();
    expect(core.pinEmbed(id: id, shown: [8, 110, 284, 420]), isTrue);
    expect(core.setPdfLength(id: id, height: 2400), isTrue);
    await open(tester, size: size, uiScale: 1.5);
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 5);
    final search = find.byType(PdfSearchBar);
    final focus = tester.widget<PdfSearchBar>(search).focus;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    for (final factor in [1.0, .4, 7.5]) {
      core.zoomAt(x: 150, y: 180, factor: factor);
      core.pan(dx: -100, dy: -160);
      coreChanged(tester);
      await wait(tester, 4);
      final rect = tester.getRect(search);
      expect(rect.height, closeTo(60, .01));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(size.width));
      expect(rect.top, greaterThanOrEqualTo(70));
      expect(rect.bottom, lessThanOrEqualTo(512));
      expect(tester.widget<PdfSearchBar>(search).focus, same(focus));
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
        Finder bar(String name) => find.byKey(ValueKey('$name-$id'));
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
            final rect = tester.getRect(bar(column ? 'pdf-top' : 'pinned-bar'));
            final expected = (embedBarHeight * next / limit).clamp(0.0, embedBarHeight) * scale;
            expect(rect.height, closeTo(expected, .01));
            expect(rect.height, lessThanOrEqualTo(previous + .001));
            previous = rect.height;
            if (!column) {
              final use = tester.getRect(find.widgetWithText(FilledButton, 'Use'));
              expect(use.width, closeTo(68 * expected / embedBarHeight, .01));
              expect(use.height, closeTo(40 * expected / embedBarHeight, .01));
            }
            expect(rect.width, closeTo(540 * next * scale, .1));
          }
          core.zoomAt(x: 12, y: 149, factor: 1 / zoom);
          await update();
        }
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await wait(tester, 6);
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
        expect(tester.getRect(bar('pdf-side')).width, closeTo(48 * scale, .01));
        final after = tester.getRect(search);
        expect(after.top, greaterThanOrEqualTo(56 * scale));
        expect(after.bottom, lessThan(size.height - tester.view.viewInsets.bottom));
        expect(after.left, greaterThanOrEqualTo(0));
        expect(after.right, lessThanOrEqualTo(width));
        expect(tester.widget<PdfSearchBar>(search).focus.hasFocus, isTrue);
        const limit = 3 * 194 / 688;
        var zoom = 1.0;
        for (final next in [limit + .0001, limit - .0001, .4, .16]) {
          core.zoomAt(x: 12, y: 0, factor: next / zoom);
          zoom = next;
          await update();
          final side = tester.getRect(bar('pdf-side'));
          final expected = (next / limit).clamp(0.0, 1.0) * scale;
          expect(side.width, closeTo(48 * expected, .01));
          expect(side.height, closeTo(194 * expected, .01));
        }
        await close(tester);
      });
    }
  }
}
