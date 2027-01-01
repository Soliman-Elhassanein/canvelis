import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/canvas_shortcuts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

void main() {
  setUpPdfWindows();
  test('hidden PDF text remains readable manually but cannot be shared', () async {
    final original = file().readAsStringSync(encoding: latin1);
    final hidden = original.replaceFirst('20 TL', '3 Tr ');
    expect(hidden, isNot(original));
    file().writeAsStringSync(hidden, encoding: latin1);
    final path = file().path;
    await openPdf(path);
    try {
      expect((await readPdfText(path, 0)).folded, contains('reading book'));
      expect(await plainPdfText(path, 0), isNull);
      expect(await plainPdfText(path, 1), isNotNull);
    } finally {
      await closePdf(path);
    }
  });
  test('a Unicode map cannot substitute other words for visible digits', () async {
    file().writeAsStringSync(_digits(), encoding: latin1);
    final path = file().path;
    await openPdf(path);
    try {
      expect((await readPdfText(path, 0)).folded, contains('secret'));
      expect(await plainPdfText(path, 0), isNull);
    } finally {
      await closePdf(path);
    }
  });

  test('a literal hash on page twelve leaves page one available', () async {
    final raw = file().readAsStringSync(encoding: latin1);
    final changed = raw.replaceFirst('Number 1332', 'Number #332');
    expect(changed, isNot(raw));
    file().writeAsStringSync(changed, encoding: latin1);
    final path = file().path;
    await openPdf(path);
    try {
      expect((await readPdfText(path, 11)).folded, contains('number #332'));
      expect((await plainPdfText(path, 0))?.folded, contains('page 1 of the reading book'));
    } finally {
      await closePdf(path);
    }
  });

  test('escaped names cannot conceal a Unicode mapping', () async {
    file().writeAsStringSync(_digits(mappingName: 'To#55nicode'), encoding: latin1);
    final path = file().path;
    await openPdf(path);
    try {
      expect((await readPdfText(path, 0)).folded, contains('secret'));
      expect(await plainPdfText(path, 0), isNull);
    } finally {
      await closePdf(path);
    }
  });

  test('large sources keep reader copy and decline excerpt extraction', () async {
    final raw = file().readAsStringSync(encoding: latin1);
    final padding = '%${'x' * (256 * 1024)}\n';
    final xref = raw.indexOf('xref');
    final padded = raw.replaceFirst('xref', '${padding}xref').replaceFirst('startxref\n$xref', 'startxref\n${xref + padding.length}');
    file().writeAsStringSync(padded, encoding: latin1);
    final path = file().path;
    await openPdf(path);
    try {
      expect((await readPdfText(path, 0)).folded, contains('reading book'));
      expect(await plainPdfText(path, 0), isNull);
    } finally {
      await closePdf(path);
    }
  });

  for (final mode in ['forward', 'reverse', 'phone', 'tablet', 'gap', 'hidden', 'partial', 'moved']) {
    testWidgets('PDF text across a visible seam: $mode', (tester) async {
      final width = mode == 'phone' ? 375.0 : mode == 'tablet' ? 820.0 : 1280.0;
      var raw = file().readAsStringSync(encoding: latin1).replaceFirst('40 540 Td', '40 120 Td');
      if (mode == 'hidden') raw = raw.replaceFirst('20 TL 40 540', '3 Tr  40 540');
      file().writeAsStringSync(raw, encoding: latin1);
      core.addPdf(
        name: 'Reader',
        original: false,
        link: 'reading.pdf',
        pages: mode == 'gap' ? const [(0, 1), (2, 1)] : const [(0, 2)],
        rect: [20, 180, width < 500 ? 335 : 540, 480],
      );
      await open(tester, size: Size(width, 800), plain: true);
      final context = tester.element(find.byType(CanvasShortcuts));
      final key = GlobalKey();
      final entry = OverlayEntry(
        builder: (_) => Positioned(right: 0, bottom: 0, child: SizedBox(key: key, width: 50, height: 50)),
      );
      Overlay.of(context).insert(entry);
      await tester.pump();
      final reader = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final first = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
      reader.scrollBy(0, first.bottom - box.size.height / 2);
      await wait(tester);
      final pages = reader.scroll!.visible.map((spot) => pdfPageRect(spot, reader.pixelRatio)).toList();
      expect(pages, hasLength(2));
      Offset at(Rect page, double x, double y) =>
          box.localToGlobal(page.topLeft + Offset(x * page.width / 440, y * page.height / 600));
      final from = at(pages.first, 34, 545);
      final to = at(pages.last, mode == 'partial' ? 220 : 409, 65);
      final added = <(String, String)>[];
      late Future<bool> Function() current;
      expect(CanvasScreen.pick(context, AssistantPick(
        panelKey: key,
        pdfText: (label, text, check) {
          added.add((label, text));
          current = check;
        },
        selected: () => {},
        add: (_, _) => fail('object'),
        crop: (_) => fail('crop'),
        done: () {},
      )), isTrue);
      await tester.pump();
      await tester.tap(find.text('PDF text'));
      await tester.pump();
      final reverse = mode == 'reverse';
      final drag = await tester.startGesture(reverse ? to : from, kind: ui.PointerDeviceKind.mouse);
      await drag.moveTo(reverse ? from : to);
      await drag.up();
      await wait(tester);
      expect(added, isEmpty);
      final add = find.text('Add excerpt');
      if (const {'gap', 'hidden', 'partial'}.contains(mode)) {
        expect(add, findsNothing);
      } else {
        const words = 'guess from the past. Number 111 marks this page.\nPage 2 of the reading book';
        expect(find.text(words), findsOneWidget);
        expect(add, findsOneWidget);
        if (mode == 'moved') {
          reader.scrollBy(0, 8);
          await wait(tester);
        }
        if (add.evaluate().isNotEmpty) await tester.tap(add);
        await wait(tester);
        if (mode == 'moved') {
          expect(added, isEmpty);
        } else {
          expect(added, [('reading.pdf · pp. 1–2 · text', words)]);
          expect(await tester.runAsync(current), isTrue);
          final modified = file().lastModifiedSync();
          file().writeAsStringSync(raw.replaceFirst('Page 2 of', 'Page 8 of'), encoding: latin1);
          file().setLastModifiedSync(modified);
          expect(await tester.runAsync(current), isFalse);
        }
      }
      entry.remove();
      await close(tester);
    });
  }

  for (final (width, cover) in [(375.0, null), (820.0, null), (1280.0, null), (1280.0, false), (1280.0, true)]) {
    final description = cover == null
        ? 'PDF text is deliberate and separate from reader copy at $width'
        : 'Add over the selected line with an external cover $cover';
    testWidgets(description, (tester) async {
      file().setLastModifiedSync(DateTime.utc(2024, 3, 1));
      core.addPdf(
        name: 'Reader',
        original: false,
        link: 'reading.pdf',
        pages: const [(0, 1)],
        rect: [20, cover == null ? 180 : 0, width < 500 ? 335 : 540, 480],
      );
      await open(tester, size: Size(width, 800), plain: true);
      final context = tester.element(find.byType(CanvasShortcuts));
      final key = GlobalKey();
      final entry = OverlayEntry(
        builder: (_) => Positioned(right: 0, bottom: 0, child: SizedBox(key: key, width: 50, height: 50)),
      );
      Overlay.of(context).insert(entry);
      await tester.pump();
      final primary = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'), (
        call,
      ) async {
        primary.add(call.method);
        return null;
      });
      final crops = <Uint8List>[];
      final words = <String>[];
      final labels = <String>[];
      late Future<bool> Function() check;
      expect(
        CanvasScreen.pick(
          context,
          AssistantPick(
            panelKey: key,
            pdfCrop: (label, png) {
              labels.add(label);
              crops.add(png);
            },
            pdfText: (label, text, current) {
              labels.add(label);
              words.add(text);
              check = current;
            },
            selected: () => {},
            add: (_, _) => fail('object'),
            crop: (_) => fail('unlabelled'),
            done: () {},
          ),
        ),
        isTrue,
      );
      await tester.pump();
      expect(find.text('PDF text'), findsOneWidget);
      final reader = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading;
      final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
      var page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
      Offset at(double x, double y) =>
          box.localToGlobal(page.topLeft + Offset(x * page.width / 440, y * page.height / 600));
      Future<void> drag({bool line = false}) async {
        final gesture = await tester.startGesture(at(38, line ? 55 : 43), kind: ui.PointerDeviceKind.mouse);
        await gesture.moveTo(at(212, line ? 55 : 65));
        await gesture.up();
        await wait(tester);
      }

      if (cover != null) {
        reader.scrollBy(0, box.globalToLocal(at(38, 55)).dy - 40);
        await wait(tester);
        page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
        final selected = Rect.fromPoints(at(38, 55) - const Offset(0, 13), at(212, 55) + const Offset(0, 13));
        final surface = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface));
        final canvas = surface.boundary.currentContext!.findRenderObject()! as RenderBox;
        final safe = surface.cards()!.single.rect.deflate(14);
        expect(safe.contains(canvas.globalToLocal(selected.topLeft)), isTrue);
        expect(safe.contains(canvas.globalToLocal(selected.bottomRight)), isTrue);
        await tester.tap(find.text('PDF text'));
        await tester.pump();
        await drag(line: true);
        const line = 'Page 1 of the reading book';
        final wordsShown = find.text(line);
        expect(wordsShown, findsOneWidget);
        expect(words, isEmpty);
        final review = find.ancestor(of: wordsShown, matching: find.byType(Material)).first;
        expect(tester.getRect(review).overlaps(selected), isTrue);
        final blocker = OverlayEntry(
          builder: (_) => Positioned.fromRect(
            rect: selected,
            child: const IgnorePointer(child: ColoredBox(color: Colors.red)),
          ),
        );
        if (cover) {
          Overlay.of(context).insert(blocker);
          await tester.pump();
        }
        await tester.tap(find.text('Add excerpt'));
        if (cover) blocker.remove();
        await wait(tester);
        expect(words, cover ? isEmpty : equals([line]));
        expect(labels, cover ? isEmpty : equals(['reading.pdf · p. 1 · text']));
        await close(tester);
        return;
      }

      if (width == 1280) {
        final cover = OverlayEntry(
          builder: (_) => Positioned.fromRect(
            rect: Rect.fromPoints(at(38, 43), at(212, 65)),
            child: const IgnorePointer(child: ColoredBox(color: Colors.red)),
          ),
        );
        Overlay.of(context).insert(cover);
        await tester.pump();
        await drag();
        expect(crops, isEmpty);
        expect(find.text('Add snapshot'), findsNothing);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        await tester.tap(find.text('PDF text'));
        await tester.pump();
        await drag(line: true);
        expect(find.text('Add excerpt'), findsNothing);
        expect(words, isEmpty);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        final gesture = await tester.startGesture(at(38, 55), kind: ui.PointerDeviceKind.mouse);
        await gesture.moveTo(at(212, 55));
        await gesture.up();
        await tester.pump();
        cover.remove();
        await tester.pump();
        await wait(tester);
        expect(find.text('Add excerpt'), findsNothing);
        expect(words, isEmpty);
        await tester.tap(find.text('PDF text'));
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
      }

      await tester.tapAt(at(50, 60));
      await tester.pump();
      expect(find.textContaining('Drag to capture'), findsOneWidget);
      expect(labels, isEmpty);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      final surface = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface));
      final boundary = surface.boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final before = (await tester.runAsync(() => boundary.toImage()))!;
      await drag();
      expect(crops, isEmpty);
      expect(labels, isEmpty);
      final preview = tester.widget<Image>(find.byKey(const ValueKey('pdf-snapshot')));
      final reviewed = (preview.image as MemoryImage).bytes;
      await tester.tap(find.text('Add snapshot'));
      await wait(tester);
      expect(labels, ['reading.pdf · p. 1 · snapshot']);
      expect(crops.single, orderedEquals(reviewed));
      expect(() => crops.single[0] = 0, throwsUnsupportedError);
      await tester.runAsync(() async {
        final codec = await ui.instantiateImageCodec(crops.single);
        final image = (await codec.getNextFrame()).image;
        final full = (await before.toByteData())!.buffer.asUint8List();
        final bytes = (await image.toByteData())!.buffer.asUint8List();
        final start = boundary.globalToLocal(at(38, 43));
        final end = boundary.globalToLocal(at(212, 65));
        expect(image.width, end.dx.floor() - start.dx.ceil());
        expect(image.height, end.dy.floor() - start.dy.ceil());
        final stride = image.width * 4;
        for (var y = 0; y < image.height; y++) {
          final offset = ((start.dy.ceil() + y) * before.width + start.dx.ceil()) * 4;
          expect(bytes.sublist(y * stride, (y + 1) * stride), full.sublist(offset, offset + stride));
        }
        expect(bytes.toSet().length, greaterThan(2));
        before.dispose();
        image.dispose();
        codec.dispose();
      });
      await tester.tap(find.text('PDF text'));
      await tester.pump();
      await drag(line: true);
      expect(find.text('Page 1 of the reading book'), findsOneWidget);
      expect(words, isEmpty);
      await tester.tap(find.text('Add excerpt'));
      await wait(tester);
      expect(words, ['Page 1 of the reading book']);
      expect(labels.last, 'reading.pdf · p. 1 · text');
      expect(reader.picker.isEmpty, isTrue);
      expect(primary, isNot(contains('selectText')));
      if (width == 1280) {
        await drag(line: true);
        final modified = file().lastModifiedSync();
        final raw = file().readAsStringSync(encoding: latin1);
        await tester.tap(find.text('Add excerpt'));
        file().writeAsStringSync(raw.replaceFirst('Page 1 of', 'Page 9 of'), encoding: latin1);
        file().setLastModifiedSync(modified);
        await wait(tester);
        expect(words, ['Page 1 of the reading book']);
        expect(labels, hasLength(2));
        file().writeAsStringSync(raw, encoding: latin1);
        file().setLastModifiedSync(modified);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
      }
      await tester.tap(find.text('PDF text'));
      await tester.pump();
      final interrupted = await tester.startGesture(at(38, 43), kind: ui.PointerDeviceKind.mouse);
      await interrupted.moveTo(at(212, 65));
      reader.scrollBy(0, 20);
      await tester.pump();
      await interrupted.up();
      await wait(tester);
      expect(labels, hasLength(2));
      reader.scrollBy(0, -20);
      await wait(tester);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      final move = await tester.startGesture(at(38, 43), kind: ui.PointerDeviceKind.mouse);
      await move.moveTo(at(212, 65));
      await move.up();
      await tester.pump();
      await tester.tap(find.text('Done'));
      await wait(tester);
      expect(labels, hasLength(2));
      expect(await tester.runAsync(check), isTrue);
      final modified = file().lastModifiedSync();
      final raw = file().readAsStringSync(encoding: latin1);
      bool? outcome;
      unawaited(check().then((fresh) => outcome = fresh));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      expect(outcome, isNull);
      file().writeAsStringSync(raw.replaceFirst('Page 1 of', 'Page 9 of'), encoding: latin1);
      file().setLastModifiedSync(modified);
      await wait(tester);
      expect(outcome, isFalse);
      expect(await tester.runAsync(check), isFalse);
      file().deleteSync();
      expect(await tester.runAsync(check), isFalse);
      await close(tester);
    });
  }
}

String _digits({String mappingName = 'ToUnicode'}) {
  const mapping = '/CIDInit /ProcSet findresource begin 12 dict begin begincmap '
      '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def '
      '/CMapName /Adobe-Identity-UCS def /CMapType 2 def 1 begincodespacerange <00> <FF> endcodespacerange '
      '6 beginbfchar <31> <0053> <32> <0045> <33> <0043> <34> <0052> <35> <0045> <36> <0054> '
      'endbfchar endcmap CMapName currentdict /CMap defineresource pop end end';
  const digits = 'BT /F1 14 Tf 40 540 Td (123456) Tj ET';
  String stream(String value) => '<< /Length ${value.length} >>\nstream\n$value\nendstream';
  final objects = [
    '<</Type/Catalog/Pages 2 0 R>>',
    '<</Type/Pages/Count 1/Kids[5 0 R]>>',
    '<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding /$mappingName 6 0 R>>',
    stream(digits),
    '<</Type/Page/Parent 2 0 R/MediaBox[0 0 440 600]/Contents 4 0 R/Resources<</Font<</F1 3 0 R>>>>>>',
    stream(mapping),
  ];
  final pdf = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[];
  for (final object in objects) {
    offsets.add(pdf.length);
    pdf.write('${offsets.length} 0 obj\n$object\nendobj\n');
  }
  final start = pdf.length;
  pdf.write('xref\n0 7\n0000000000 65535 f \n');
  for (final offset in offsets) {
    pdf.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  pdf.write('trailer\n<</Size 7/Root 1 0 R>>\nstartxref\n$start\n%%EOF\n');
  return pdf.toString();
}
