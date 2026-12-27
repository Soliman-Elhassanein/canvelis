import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/canvas/render/typed_page_layout.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

Future<Uint8List> _makePng(WidgetTester tester, int width, int height, Color color) async {
  return (await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), Paint()..color = color);
    canvas.drawLine(
      Offset(0, height * 0.5),
      Offset(width.toDouble(), height * 0.5),
      Paint()
        ..color = BrandTokens.light.penTip
        ..strokeWidth = 6,
    );
    final image = await recorder.endRecording().toImage(width, height);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data!.buffer.asUint8List();
  }))!;
}

Future<int> _registerPng(WidgetTester tester, Uint8List bytes) async {
  final budget = core.pageImageBudget();
  final intake = (await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: budget)))!;
  return core.registerPageImages(items: [intake.item!]).single;
}

String _longDocument(int paragraphs) => [
  '# Wave notes',
  for (var i = 1; i <= paragraphs; i++)
    'Paragraph $i: Measure ten cycles carefully to reduce timing error when finding the wave period and frequency.',
].join('\n\n');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('Text menu offers Continuous, A4, and Letter using PageSizePreset dimensions', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-page')));
    await frames(tester);
    expect(find.byKey(const ValueKey('text-choice-continuous')), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-a4')), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-letter')), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-open-md')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('text-choice-a4')));
    await frames(tester);
    await press(tester, const Offset(160, 120));
    await type(tester, 'A4 page');
    await key(tester, LogicalKeyboardKey.escape);
    final a4Id = core.listEmbeds().single.id;
    final a4 = core.typedPage(id: a4Id)!;
    expect(a4.paperWidthMm, PageSizePreset.a4.shortMm);
    expect(a4.paperHeightMm, PageSizePreset.a4.longMm);

    core.newCanvas();
    coreChanged(tester);
    await frames(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-page')));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-letter')));
    await frames(tester);
    await press(tester, const Offset(160, 120));
    await type(tester, 'Letter page');
    await key(tester, LogicalKeyboardKey.escape);
    final letterId = core.listEmbeds().single.id;
    final letter = core.typedPage(id: letterId)!;
    expect(letter.paperWidthMm, PageSizePreset.letter.shortMm);
    expect(letter.paperHeightMm, PageSizePreset.letter.longMm);
  });

  test('A4 pagination splits strictly at line boundaries, handles RTL, and updates incrementally', () {
    final width = typedPagePresetSize(PageSizePreset.a4).width;
    final text = _longDocument(40);
    final page = core.TypedPageOut(
      text: text,
      images: Uint32List(0),
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      stamp: 1,
    );
    final layout = TypedPageLayout.light(page, width);
    expect(layout.sheets.length, greaterThanOrEqualTo(2));
    for (final slice in layout.slices) {
      final sheet = layout.sheets[slice.sheet];
      final area = slice.area;
      expect(area.top, greaterThanOrEqualTo(sheet.top - 0.5));
      expect(area.bottom, lessThanOrEqualTo(sheet.bottom + 0.5));
    }

    final edited = text.replaceFirst('Wave notes', 'Wave note!');
    layout.update(
      edited,
      width: width,
      ink: BrandTokens.light.ink,
      paper: BrandTokens.light.desk,
      sheetColor: BrandTokens.light.sheetPlain,
      lineColor: documentLine,
      subtleInk: documentSubtleInk,
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
    );
    expect(layout.lastShapedBlocks, 1);
    expect(layout.lastPaginatedBlocks, lessThan(layout.blockCount));

    final rtlText = [
      for (var i = 1; i <= 45; i++)
        'فقرة $i: نقيس زمن عشر دورات متتالية بدقة حتى نجد **الدور** والتردد للموجة.',
    ].join('\n\n');
    final rtlLayout = TypedPageLayout.light(
      core.TypedPageOut(
        text: rtlText,
        images: Uint32List(0),
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        stamp: 2,
      ),
      width,
    );
    expect(rtlLayout.sheets.length, greaterThanOrEqualTo(2));
    expect(rtlLayout.slices.any((s) => s.block.fromRight), isTrue);
    for (final slice in rtlLayout.slices) {
      final sheet = rtlLayout.sheets[slice.sheet];
      expect(slice.area.top, greaterThanOrEqualTo(sheet.top - 0.5));
      expect(slice.area.bottom, lessThanOrEqualTo(sheet.bottom + 0.5));
    }

    final longParagraph = List.generate(38, (i) => 'Line group $i keeps sentences together cleanly across an exact A4 sheet boundary.').join(' ');
    final splitText = '${_longDocument(8)}\n\n$longParagraph';
    final splitLayout = TypedPageLayout.light(
      core.TypedPageOut(
        text: splitText,
        images: Uint32List(0),
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        stamp: 3,
      ),
      width,
    );
    expect(splitLayout.sheets.length, greaterThanOrEqualTo(2));
    final crossing = splitLayout.slices.where((s) => s.clipLocal != null && !s.marker).toList();
    expect(crossing.length, greaterThanOrEqualTo(2));
    final onFirst = crossing.firstWhere((s) => s.sheet == 0);
    final onSecond = crossing.firstWhere((s) => s.sheet == 1 && s.block == onFirst.block);
    expect(onFirst.lastLine + 1, onSecond.firstLine);
    expect(onFirst.area.bottom, lessThanOrEqualTo(splitLayout.sheets[0].bottom - typedPageSheetPadding.bottom + 1.0));
    expect(onSecond.area.top, greaterThanOrEqualTo(splitLayout.sheets[1].top + typedPageSheetPadding.top - 1.0));

    final p1 = splitLayout.sourceAt(onFirst.area.center);
    final p2 = splitLayout.sourceAt(onSecond.area.center);
    expect(p1, isNotNull);
    expect(p2, isNotNull);
    expect(p2!, greaterThan(p1!));
    splitLayout.dispose();
    rtlLayout.dispose();
    layout.dispose();
  });

  testWidgets('multi-sheet selection and picture paste while typing keep surrounding text intact', (tester) async {
    const channel = MethodChannel('ink_layer');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final png = await _makePng(tester, 320, 180, BrandTokens.light.ink);
    final pasted = (await tester.runAsync(() => AddImages().takeForPage([ImageBytes(png)])))!;
    expect(pasted, hasLength(1));
    expect(pasted.single.$1, 'image');
    expect(pasted.single.$2, greaterThan(0));

    final tmp = Directory.systemTemp.createTempSync('canvelis_paste_typing_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final imgFile = File('${tmp.path}/clip.png')..writeAsBytesSync(png);
    core.newCanvas();
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(penPopupShown: true),
        pickImageFile: () async => imgFile.path,
      ),
    ));
    await frames(tester);

    final size = typedPagePresetSize(PageSizePreset.a4);
    final text = '${_longDocument(24)}\n\nTAIL_MARKER';
    final id = core.addTypedPage(
      name: 'Multi sheet',
      text: text,
      images: const [],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [120, 80, size.width, 500],
    )!;
    core.floatEmbed(id: id);
    coreChanged(tester);
    await frames(tester);

    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('page-scroll-$id'))));
    await frames(tester);
    expect(field, findsOneWidget);
    final controller = tester.widget<TextField>(field).controller!;
    final start = controller.text.indexOf('Paragraph 2:');
    final end = controller.text.indexOf('TAIL_MARKER');
    expect(start, greaterThan(0));
    expect(end, greaterThan(start));
    controller.selection = TextSelection(baseOffset: start, extentOffset: end);
    const replacement = 'BRIDGED\n\n';
    tester.testTextInput.updateEditingValue(
      controller.value.replaced(controller.selection, replacement).copyWith(
        selection: TextSelection.collapsed(offset: start + replacement.length),
      ),
    );
    await frames(tester);
    await key(tester, LogicalKeyboardKey.escape);
    final afterCrossSheet = core.typedPage(id: id)!.text;
    expect(afterCrossSheet, contains('BRIDGED'));
    expect(afterCrossSheet, contains('TAIL_MARKER'));
    expect(afterCrossSheet, isNot(contains('Paragraph 2:')));

    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('page-scroll-$id'))));
    await frames(tester);
    final activeController = tester.widget<TextField>(field).controller!;
    final mid = activeController.text.indexOf('TAIL_MARKER');
    activeController.selection = TextSelection.collapsed(offset: mid);
    await openPill(tester, id);
    await tester.tap(find.byKey(ValueKey('page-picture-$id')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await frames(tester);
    expect(activeController.text, contains('![clip.png](asset:'));
    expect(activeController.text, contains('BRIDGED'));
    expect(activeController.text, contains('TAIL_MARKER'));
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.typedPage(id: id)!.images, isNotEmpty);
  });

  testWidgets('oversize inline image is constrained, missing image keeps words, and picture button inserts and prunes', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    final tmp = Directory.systemTemp.createTempSync('canvelis_page_img_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final png = await _makePng(tester, 1600, 1200, BrandTokens.light.ink);
    final imgFile = File('${tmp.path}/wave.png')..writeAsBytesSync(png);

    core.newCanvas();
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(penPopupShown: true),
        pickImageFile: () async => imgFile.path,
      ),
    ));
    await frames(tester);

    final size = typedPagePresetSize(PageSizePreset.a4);
    final id = core.addTypedPage(
      name: 'Wave notes',
      text: 'Before\n![gone](asset:999)\n![rel](missing.png)\nAfter',
      images: const [999],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [100, 80, size.width, size.height],
    )!;
    coreChanged(tester);
    await frames(tester);

    final missingLayout = TypedPageLayout.light(core.typedPage(id: id)!, size.width);
    expect(missingLayout.images.where((img) => img.missing), hasLength(2));
    expect(missingLayout.plain, contains('Before'));
    expect(missingLayout.plain, contains('After'));
    missingLayout.dispose();

    await openPill(tester, id);
    await tester.tap(find.byKey(ValueKey('page-picture-$id')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await frames(tester);

    final updated = core.typedPage(id: id)!;
    expect(updated.text, contains('![wave.png](asset:'));
    final realId = referencedAssetIds(updated.text).firstWhere((a) => a != 999);
    expect(updated.images, contains(realId));

    final withImage = TypedPageLayout.light(
      updated,
      size.width,
      imageInfo: (aid) {
        final info = core.imageAssetInfo(assetId: aid);
        return info == null ? null : (info.$1, info.$2);
      },
    );
    final placed = withImage.images.firstWhere((img) => img.assetId == realId);
    final maxW = size.width - 2 * typedPageTrayInset - typedPageSheetPadding.horizontal;
    expect(placed.rect.width, lessThanOrEqualTo(maxW + 0.5));
    expect(placed.rect.height / placed.rect.width, closeTo(1200 / 1600, 0.02));
    withImage.dispose();

    final beforeCount = core.typedPage(id: id)!.images.length;
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(160, 120));
    expect(field, findsOneWidget);
    final textField = tester.widget<TextField>(field);
    textField.controller!.selection = TextSelection(baseOffset: 0, extentOffset: textField.controller!.text.length);
    await type(tester, 'Cleaned');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.typedPage(id: id)!.images, isEmpty);
    expect(beforeCount, greaterThan(0));
    core.undo();
    expect(core.typedPage(id: id)!.images, contains(realId));
  });

  testWidgets('far-away page hides controls and thumbnail/PNG/PDF/SVG export include A4 page and image', (tester) async {
    await openCanvas(tester);
    final png = await _makePng(tester, 400, 240, BrandTokens.light.ink);
    final assetId = await _registerPng(tester, png);
    final size = typedPagePresetSize(PageSizePreset.a4);
    final text = '# Period\n\nTime one cycle from peak to peak.\n\n![wave](asset:$assetId)';
    final id = core.addTypedPage(
      name: 'Wave notes',
      text: text,
      images: [assetId],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [100, 80, size.width, size.height],
    )!;
    coreChanged(tester);
    await frames(tester);

    expect(faceOf(id), findsOneWidget);
    core.zoomAt(x: 640, y: 400, factor: 120.0);
    coreChanged(tester);
    await frames(tester);
    expect(faceOf(id), findsOneWidget);
    core.zoomAt(x: 640, y: 400, factor: 41 / (120 * size.width));
    coreChanged(tester);
    await frames(tester);
    expect(tester.getSize(faceOf(id)).width, 40);
    core.zoomAt(x: 640, y: 400, factor: 39 / 41);
    coreChanged(tester);
    await frames(tester);
    expect(faceOf(id), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);

    final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 4))))!;
    final preview = (await tester.runAsync(() => core.previewStrokes(bytes: saved, maxPoints: 10)))!;
    expect(preview.ok, isTrue);
    final pEmbed = preview.embeds.single;
    expect(pEmbed.page?.text, text);
    expect(pEmbed.pageImages, hasLength(1));

    final prevDir = Directory.systemTemp.createTempSync('canvelis_prev_');
    addTearDown(() => prevDir.deleteSync(recursive: true));
    final cnvlFile = File('${prevDir.path}/notes.cnvl')..writeAsBytesSync(saved);
    final thumb = (await tester.runAsync(() => PreviewCache(cacheDirectory: prevDir.path).getPreview(cnvlFile.path, title: 'Wave notes')))!;
    expect(thumb.status, PreviewStatus.ready);
    expect(thumb.pngBytes!.length, greaterThan(100));

    final handle = core.exportSnapshot(viewportW: 1280, viewportH: 800);
    final exporter = CanvasExport(snapshot: handle, pages: false, overlap: HighlighterOverlap.blend, screenPng: null);
    final pngBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas))))!;
    final pdfBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas))))!;
    final svgBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.svg, ExportRange.wholeCanvas))))!;
    expect(pngBytes.length, greaterThan(100));
    expect(latin1.decode(pdfBytes), startsWith('%PDF-'));
    expect(pdfBytes.length, greaterThan(1000));
    final svgText = utf8.decode(svgBytes);
    expect(svgText, contains('aria-label="Period'));
    expect(svgText, contains('data:image/png;base64,'));
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('step3 screenshots at ${width.toInt()}px', (tester) async {
      final view = Size(width, 800);
      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      await key(tester, LogicalKeyboardKey.keyT);
      await tester.tap(find.byKey(const ValueKey('text-choice-page')));
      await frames(tester);
      await keep(tester, 'step3-menu-${width.toInt()}');
      await key(tester, LogicalKeyboardKey.escape);

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final png = await _makePng(tester, 480, 260, BrandTokens.light.ink);
      final assetId = await _registerPng(tester, png);
      final a4 = typedPagePresetSize(PageSizePreset.a4);
      final pageWidth = width < 500 ? 343.0 : math.min(a4.width, width - 120);
      final breakText = '${_longDocument(16)}\n\n![wave](asset:$assetId)\n\nAfter the picture.';
      final layout = TypedPageLayout.light(
        core.TypedPageOut(
          text: breakText,
          images: Uint32List.fromList([assetId]),
          paperWidthMm: PageSizePreset.a4.shortMm,
          paperHeightMm: PageSizePreset.a4.longMm,
          stamp: 1,
        ),
        pageWidth,
        imageInfo: (aid) => aid == assetId ? (480, 260) : null,
      );
      final breakId = core.addTypedPage(
        name: 'Wave notes',
        text: breakText,
        images: [assetId],
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        rect: [16, 80, pageWidth, layout.box.height],
      )!;
      layout.dispose();
      core.floatEmbed(id: breakId);
      coreChanged(tester);
      await frames(tester);
      final scroll = tester.widget<SingleChildScrollView>(find.byKey(ValueKey('page-scroll-$breakId'))).controller!;
      if (scroll.hasClients && scroll.position.maxScrollExtent > 0) {
        final fraction = width < 500 ? 0.72 : 0.55;
        scroll.jumpTo((scroll.position.maxScrollExtent * fraction).clamp(0.0, scroll.position.maxScrollExtent));
        await frames(tester);
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      await keep(tester, 'step3-a4-break-${width.toInt()}');

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final imgAsset = await _registerPng(tester, png);
      final imgPageW = width < 500 ? 343.0 : 520.0;
      final imgText = '# Period\n\nTime one cycle from peak to peak.\n\n![wave](asset:$imgAsset)\n\nThe period is T = 1/f.';
      final imgLayout = TypedPageLayout.light(
        core.TypedPageOut(
          text: imgText,
          images: Uint32List.fromList([imgAsset]),
          stamp: 1,
        ),
        imgPageW,
        imageInfo: (aid) => aid == imgAsset ? (480, 260) : null,
      );
      core.addTypedPage(
        name: 'Wave notes',
        text: imgText,
        images: [imgAsset],
        rect: [16, 100, imgPageW, imgLayout.box.height],
      );
      imgLayout.dispose();
      coreChanged(tester);
      await frames(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      await keep(tester, 'step3-inline-image-${width.toInt()}');

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final farAsset = await _registerPng(tester, png);
      final farId = core.addTypedPage(
        name: 'Wave notes',
        text: imgText,
        images: [farAsset],
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        rect: [width / 2 - a4.width / 2, 400 - a4.height / 2, a4.width, a4.height],
      )!;
      expect(farId, greaterThan(0));
      coreChanged(tester);
      await frames(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      core.zoomAt(x: width / 2, y: 400, factor: 108 / a4.width);
      coreChanged(tester);
      await frames(tester);
      await keep(tester, 'step3-far-preview-${width.toInt()}');
    });
  }
}
