import 'dart:convert';
import 'dart:ui' as ui;

import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_excerpt.dart';
import 'package:canvelis/canvas/adapters/pdf_worker.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

void main() {
  setUpPdfWindows();
  test('worker rechecks permission immediately before dispatch', () async {
    var checks = 0;
    await expectLater(PdfWorker.shared.run(() => 1, wanted: () => ++checks == 1), throwsA(isA<PdfJobDropped>()));
    expect(checks, 2);
  });

  for (final kib in [100, 128, 150]) {
    testWidgets('admission counts each of two ${kib}KiB sources once', (tester) async {
      final raw = file().readAsStringSync(encoding: latin1);
      final padded = raw.replaceFirst('startxref', '%${' ' * (kib * 1024 - raw.length - 2)}\nstartxref');
      expect(padded.length, kib * 1024);
      for (final (index, name) in ['reading', 'other'].indexed) {
        file(name).writeAsStringSync(padded, encoding: latin1);
        core.addPdf(
          name: name,
          original: false,
          link: '$name.pdf',
          pages: const [(0, 1)],
          rect: [20.0 + index * 340, 180, 315, 475],
        );
      }
      await open(tester, plain: true, size: const Size(1280, 800));
      await tester.tap(find.byTooltip('Assistant'));
      await wait(tester);
      await tester.tap(find.byTooltip('Pick from canvas'));
      await wait(tester);
      final surface = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface));
      final boundary = surface.boundary.currentContext!.findRenderObject()! as RenderBox;
      final pages = tester.widgetList<PdfPagesView>(find.byType(PdfPagesView)).map((view) {
        final reader = view.reading;
        final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
        final page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
        final point = boundary.globalToLocal(box.localToGlobal(page.topLeft + const Offset(40, 55)));
        return PdfExcerpt.start(reader, boundary, point, () => true)!;
      }).toList();
      expect(pages, hasLength(2));
      Future<void> addPage(PdfExcerpt page) async {
        surface.request.pdfText!('${page.label} · text', 'words', page.current);
        await wait(tester);
      }

      await addPage(pages.first);
      await addPage(pages.first);
      expect(find.byType(InputChip), findsNWidgets(2));
      await addPage(pages.last);
      expect(find.byType(InputChip), findsNWidgets(kib > 128 ? 2 : 3));
      final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
      var handoffs = 0;
      expect(
        await tester.runAsync(
          () => panel.validatePdf(
            () => true,
            handoff: () {
              handoffs++;
            },
          ),
        ),
        isTrue,
      );
      expect(handoffs, 1);
      await close(tester);
    });
  }

  for (final (width, placement) in [(375.0, 'dock'), (820.0, 'dock'), (1280.0, 'float'), (1280.0, 'pin')]) {
    testWidgets('snapshot stays above $placement at $width until cancellation', (tester) async {
      final moved = placement != 'dock';
      core.addPdf(
        name: 'Reader',
        original: false,
        link: 'reading.pdf',
        pages: const [(0, 1)],
        rect: [moved ? 480.0 : 20.0, width == 375 ? 95.0 : 180.0, moved ? 480.0 : 295.0, 480],
      );
      await open(tester, plain: true, size: Size(width, width == 375 ? 500 : 812));
      Future<void> tap(Finder target) async {
        await tester.tap(target.hitTestable());
        await wait(tester);
      }

      await tap(find.byTooltip('Assistant'));
      final panel = find.byKey(const ValueKey('assistant-frame'));
      if (moved) {
        await tester.drag(find.text('Assistant'), const Offset(8, 110) - tester.getTopLeft(panel));
        await wait(tester);
        if (placement == 'pin') await tap(find.byTooltip('Pin to canvas'));
      }
      await tap(find.byTooltip('Pick from canvas'));
      final reader = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
      Offset at(double x, double y) =>
          box.localToGlobal(page.topLeft + Offset(x * page.width / 440, y * page.height / 600));
      await tap(find.text('Crop'));
      final drag = await tester.startGesture(at(38, 43), kind: ui.PointerDeviceKind.mouse);
      await drag.moveTo(at(212, 65));
      await drag.up();
      final preview = find.byKey(const ValueKey('pdf-snapshot'));
      final add = find.widgetWithText(FilledButton, 'Add snapshot');
      for (var i = 0; i < 500 && preview.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(tester.widget<FilledButton>(add).onPressed, isNull);
      await wait(tester);
      final pixels = find.descendant(of: preview, matching: find.byType(RawImage));
      if (moved) expect(tester.getRect(panel).contains(tester.getCenter(pixels)), isTrue);
      expect(pixels.hitTestable(), findsOneWidget);
      expect(tester.widget<FilledButton>(add).onPressed, isNotNull);
      expect(tester.getBottomLeft(add).dy, lessThanOrEqualTo(tester.view.physicalSize.height));
      if (placement == 'pin') {
        tester.view.viewInsets = const FakeViewPadding(bottom: 110);
        await wait(tester);
      } else {
        await tap(find.text('Cancel'));
      }
      expect(preview, findsNothing);
      expect(find.byType(InputChip), findsNothing);
      await close(tester);
    });
  }

  testWidgets('a reviewed large PDF snapshot survives replacement and removal drops it', (tester) async {
    final raw = file().readAsStringSync(encoding: latin1);
    final padded = raw.replaceFirst('startxref', '%${' ' * 524288}\nstartxref');
    file().writeAsStringSync(padded, encoding: latin1);
    core.addPdf(name: 'Reader', original: false, link: 'reading.pdf', pages: const [(0, 1)], rect: [20, 180, 540, 480]);
    await open(tester, plain: true);
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await wait(tester);
    }

    await tap(find.byTooltip('Assistant'));
    await tap(find.byTooltip('Pick from canvas'));
    final reader = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
    final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
    final page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
    Offset at(double x, double y) => box.localToGlobal(page.topLeft + Offset(x * page.width / 440, y * page.height / 600));
    Future<void> capture() async {
      await tap(find.text('Crop'));
      final gesture = await tester.startGesture(at(38, 43), kind: ui.PointerDeviceKind.mouse);
      await gesture.moveTo(at(212, 65));
      await gesture.up();
      await wait(tester);
      expect(find.byType(InputChip), findsNothing);
    }

    await capture();
    await tap(find.text('Cancel'));
    expect(find.byType(InputChip), findsNothing);
    await capture();
    final preview = tester.widget<Image>(find.byKey(const ValueKey('pdf-snapshot')));
    final reviewed = (preview.image as MemoryImage).bytes;
    final changed = padded.replaceFirst('Page 1 of', 'Page 9 of');
    expect(changed, isNot(padded));
    file().writeAsStringSync(changed, encoding: latin1);
    await tap(find.text('Add snapshot'));
    expect(find.byType(InputChip), findsOneWidget);
    file().deleteSync();
    final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
    var sent = false;
    expect(await panel.validatePdf(() => true, handoff: () => sent = true), isTrue);
    expect(sent, isTrue);
    await tap(find.byTooltip('Inspect context'));
    final picture = tester.widget<Image>(find.descendant(of: find.byType(AlertDialog), matching: find.byType(Image)));
    expect((picture.image as MemoryImage).bytes, orderedEquals(reviewed));
    await tap(find.text('Remove'));
    expect(find.byType(InputChip), findsNothing);
    await close(tester);
  });

  for (final rewrite in [true, false]) {
    testWidgets(
      rewrite
          ? 'reject a same-size PDF replacement during Add excerpt'
          : 'review only the named PDF selection, remove it and ignore late callbacks',
      (tester) async {
        core.addPdf(
          name: 'Reader',
          original: false,
          link: 'reading.pdf',
          pages: const [(0, 1)],
          rect: [20, 180, 540, 480],
        );
        await open(tester, plain: true);
        Future<void> tap(Finder finder) async {
          await tester.tap(finder);
          await wait(tester);
        }

        await tap(find.byTooltip('Assistant'));
        final draft = find.byKey(const ValueKey('assistant-draft'));
        await tester.enterText(draft, 'Compare');
        await tap(find.byTooltip('Pick from canvas'));
        final reader = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
        final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
        final page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
        Offset at(double x, double y) =>
            box.localToGlobal(page.topLeft + Offset(x * page.width / 440, y * page.height / 600));
        Future<void> drag(double y) async {
          final gesture = await tester.startGesture(at(38, y), kind: ui.PointerDeviceKind.mouse);
          await gesture.moveTo(at(212, y));
          await gesture.up();
          await wait(tester);
        }

        await tap(find.text('PDF text'));
        await drag(300);
        expect(find.byType(InputChip), findsNothing);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        await drag(55);
        expect(find.byType(InputChip), findsNothing);
        if (rewrite) {
          await tester.tap(find.text('Add excerpt'));
          final stamp = file().lastModifiedSync();
          final raw = file().readAsStringSync(encoding: latin1);
          file().writeAsStringSync(raw.replaceFirst('Page 1 of', 'Page 9 of'), encoding: latin1);
          file().setLastModifiedSync(stamp);
          await wait(tester);
          expect(find.byType(InputChip), findsNothing);
          expect(tester.widget<TextField>(draft).controller!.text, 'Compare');
          await close(tester);
          return;
        }
        await tap(find.text('Add excerpt'));
        const label = 'reading.pdf · p. 1 · text';
        expect(find.text(label), findsOneWidget);
        final request = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface)).request;
        await tap(find.text('Crop'));
        final gesture = await tester.startGesture(at(38, 43), kind: ui.PointerDeviceKind.mouse);
        await gesture.moveTo(at(212, 65));
        await gesture.up();
        await wait(tester);
        expect(find.byType(InputChip), findsOneWidget);
        await tap(find.text('Add snapshot'));
        const crop = 'reading.pdf · p. 1 · snapshot';
        expect(find.text(crop), findsOneWidget);
        final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
        expect(await tester.runAsync(() => panel.validatePdf(() => true)), isTrue);
        await tap(find.byTooltip('Inspect context'));
        expect(find.text('Locate'), findsNothing);
        expect(find.text('Page 1 of the reading book'), findsOneWidget);
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.byType(Image)), findsOneWidget);
        await tap(find.text('Remove').first);
        expect(find.byType(InputChip), findsOneWidget);
        await tap(find.byTooltip('Pick from canvas'));
        request.pdfText!(label, 'late', () async => true);
        await tester.pump();
        expect(find.byType(InputChip), findsOneWidget);
        file().deleteSync();
        expect(await tester.runAsync(() => panel.validatePdf(() => true)), isFalse);
        expect(find.byType(InputChip), findsOneWidget);
        await tap(find.byType(InputChip));
        await tap(find.text('Remove'));
        expect(find.byType(InputChip), findsNothing);
        expect(tester.widget<TextField>(draft).controller!.text, 'Compare');
        await close(tester);
      },
    );
  }
}
