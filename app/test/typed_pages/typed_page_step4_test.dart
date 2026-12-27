import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/export/markdown_page.dart';
import 'package:canvelis/export/save_target.dart';
import 'package:canvelis/main.dart' show CanvasScreen, launchCanvasPath;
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('round-trip without pictures creates no sibling folder', (tester) async {
    final dir = Directory.systemTemp.createTempSync('canvelis_md_text_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath = '${dir.path}/Notes.md';
    const content = '# Notes\n\nPlain words only.\n';

    final saved = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Notes',
      text: content,
      target: MarkdownSaveFile(outPath),
      readAsset: (_) => null,
    )))!;
    expect(saved.cancelled, isFalse);
    expect(saved.fail, isNull);
    expect(saved.saved!.imagesFolder, isNull);
    expect(File(outPath).readAsStringSync(), content);
    expect(dir.listSync().map((e) => e.uri.pathSegments.last).toList(), ['Notes.md']);

    final imported = (await tester.runAsync(() => importMarkdownPage(
      filePath: outPath,
      fileName: 'Notes.md',
      bytes: File(outPath).readAsBytesSync(),
    )))!;
    expect(imported.error, isNull);
    expect(imported.name, 'Notes');
    expect(imported.text, content);
    expect(imported.images, isEmpty);
    expect(imported.unreadablePictures, 0);
  });

  testWidgets('round-trip with pictures writes sibling folder first, keeps code fences, and avoids overwriting user files', (tester) async {
    core.newCanvas();
    final dir = Directory.systemTemp.createTempSync('canvelis_md_img_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final png = await _makePng(tester, 200, 120, BrandTokens.light.ink);
    final assetId = await _registerPng(tester, png);

    final oldFolder = Directory('${dir.path}/Wave notes_images')..createSync();
    final sentinel = File('${oldFolder.path}/keep.txt')..writeAsStringSync('user file');

    final mdPath = '${dir.path}/Wave notes.md';
    final pageText = '# Wave notes\n\n![wave](asset:$assetId)\n\n```\n![code](asset:$assetId)\n```\n\n![wave again](asset:$assetId)';
    final first = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Wave notes',
      text: pageText,
      target: MarkdownSaveFile(mdPath),
    )))!;
    expect(first.fail, isNull);
    expect(first.cancelled, isFalse);
    expect(first.saved!.imagesFolder, endsWith('Wave notes_images-2'));
    expect(sentinel.readAsStringSync(), 'user file');
    expect(File(mdPath).existsSync(), isTrue);

    final mdBody = File(mdPath).readAsStringSync();
    expect(mdBody, contains('![wave](Wave%20notes_images-2/wave.png)'));
    expect(mdBody, contains('![wave again](Wave%20notes_images-2/wave.png)'));
    expect(mdBody, contains('```\n![code](asset:$assetId)\n```'));
    expect(Directory('${dir.path}/Wave notes_images-2').listSync(), hasLength(1));

    core.newCanvas();
    final imported = (await tester.runAsync(() => importMarkdownPage(
      filePath: mdPath,
      fileName: 'Wave notes.md',
      bytes: File(mdPath).readAsBytesSync(),
    )))!;
    expect(imported.error, isNull);
    expect(imported.unreadablePictures, 0);
    expect(imported.images, hasLength(1));
    final newId = imported.images.single;
    expect(imported.text, contains('![wave](asset:$newId)'));
    expect(imported.text, contains('![wave again](asset:$newId)'));
    expect(imported.text, contains('```\n![code](asset:$assetId)\n```'));
    expect(referencedAssetIds(imported.text), [newId]);

    final folderSave = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Wave notes',
      text: imported.text,
      target: MarkdownSaveFolder(dir.path),
    )))!;
    expect(folderSave.fail, isNull);
    expect(folderSave.saved!.fileName, 'Wave notes-2.md');
    expect(folderSave.saved!.imagesFolder, endsWith('Wave notes-2_images'));
    expect(File(mdPath).readAsStringSync(), mdBody);
    expect(sentinel.readAsStringSync(), 'user file');
  });

  testWidgets('interrupted or failing picture write leaves existing .md untouched and cleans up partial folder', (tester) async {
    final dir = Directory.systemTemp.createTempSync('canvelis_md_fail_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final mdPath = '${dir.path}/Notes.md';
    File(mdPath).writeAsStringSync('ORIGINAL');
    final pngA = await _makePng(tester, 80, 60, BrandTokens.light.ink);
    final pngB = await _makePng(tester, 90, 70, BrandTokens.light.penTip);

    var writes = 0;
    final failed = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Notes',
      text: '![first](asset:1)\n\n![second](asset:2)',
      target: MarkdownSaveFile(mdPath),
      readAsset: (id) => id == 1 ? pngA : (id == 2 ? pngB : null),
      writeImageFile: (file, bytes) async {
        writes++;
        await file.writeAsBytes(bytes, flush: true);
        if (writes == 2) throw const FileSystemException('disk full', '', OSError('No space', 28));
      },
    )))!;
    expect(failed.cancelled, isFalse);
    expect(failed.fail, ExportFailReason.noSpace);
    expect(File(mdPath).readAsStringSync(), 'ORIGINAL');
    expect(Directory('${dir.path}/Notes_images').existsSync(), isFalse);

    var checks = 0;
    final cancelled = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Notes',
      text: '![first](asset:1)\n\n![second](asset:2)',
      target: MarkdownSaveFile(mdPath),
      readAsset: (id) => id == 1 ? pngA : (id == 2 ? pngB : null),
      isCancelled: () => ++checks >= 3,
    )))!;
    expect(cancelled.cancelled, isTrue);
    expect(cancelled.fail, isNull);
    expect(File(mdPath).readAsStringSync(), 'ORIGINAL');
    expect(Directory('${dir.path}/Notes_images').existsSync(), isFalse);
  });

  testWidgets('folder-mode save handles missing and read-only directories cleanly', (tester) async {
    final dir = Directory.systemTemp.createTempSync('canvelis_md_mobile_');
    addTearDown(() {
      Process.runSync('chmod', ['-R', 'u+w', dir.path]);
      dir.deleteSync(recursive: true);
    });
    final missing = (await tester.runAsync(() => saveMarkdownPage(
      pageName: 'Notes',
      text: 'Hello',
      target: MarkdownSaveFolder('${dir.path}/gone'),
      readAsset: (_) => null,
    )))!;
    expect(missing.fail, ExportFailReason.placeGone);

    if (Platform.isLinux) {
      final locked = Directory('${dir.path}/locked')..createSync();
      expect(Process.runSync('chmod', ['a-w', locked.path]).exitCode, 0);
      final denied = (await tester.runAsync(() => saveMarkdownPage(
        pageName: 'Notes',
        text: 'Hello',
        target: MarkdownSaveFolder(locked.path),
        readAsset: (_) => null,
      )))!;
      expect(denied.fail, ExportFailReason.noPermission);
    }
  });

  testWidgets('open refuses escaping paths, symlinks, URLs, and missing files while keeping links and showing one toast', (tester) async {
    final root = Directory.systemTemp.createTempSync('canvelis_md_sec_');
    addTearDown(() => root.deleteSync(recursive: true));
    final outside = Directory('${root.path}/outside')..createSync();
    final chosen = Directory('${root.path}/chosen')..createSync();
    final sub = Directory('${chosen.path}/sub')..createSync();
    final pngA = await _makePng(tester, 120, 80, BrandTokens.light.ink);
    final pngB = await _makePng(tester, 120, 80, BrandTokens.light.penTip);

    final outsidePng = File('${outside.path}/secret.png')..writeAsBytesSync(pngA);
    File('${sub.path}/local.png').writeAsBytesSync(pngA);
    final insidePng2 = File('${sub.path}/local2.png')..writeAsBytesSync(pngB);
    Link('${chosen.path}/escape.png').createSync(outsidePng.path);
    Link('${chosen.path}/local_link.png').createSync(insidePng2.path);

    final mdText = [
      '# Safety check',
      '![ok](sub/local.png)',
      '![oklink](local_link.png)',
      '![dotdot](../outside/secret.png)',
      '![abs](${outsidePng.path})',
      '![escape](escape.png)',
      '![web](https://example.com/pic.png)',
      '![data](data:image/png;base64,AA==)',
      '![missing](missing.png)',
      '![fakeasset](asset:77)',
    ].join('\n\n');
    final mdFile = File('${chosen.path}/safety.md')..writeAsStringSync(mdText);

    core.newCanvas();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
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
        pickMarkdownFileFn: () async => (
          path: mdFile.path,
          name: 'safety.md',
          bytes: mdFile.readAsBytesSync(),
        ),
      ),
    ));
    await frames(tester);

    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-open-md')));
    for (var i = 0; i < 40 && core.listEmbeds().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await frames(tester);

    final pageId = core.listEmbeds().single.id;
    final page = core.typedPage(id: pageId)!;
    expect(page.images, hasLength(2));
    expect(page.text, contains('![ok](asset:${page.images[0]})'));
    expect(page.text, contains('![oklink](asset:${page.images[1]})'));
    expect(page.text, contains('![dotdot](../outside/secret.png)'));
    expect(page.text, contains('![abs](${outsidePng.path})'));
    expect(page.text, contains('![escape](escape.png)'));
    expect(page.text, contains('![web](https://example.com/pic.png)'));
    expect(page.text, contains('![data](data:image/png;base64,AA==)'));
    expect(page.text, contains('![missing](missing.png)'));
    expect(page.text, contains('![fakeasset](asset:77)'));
    expect(find.text("7 pictures couldn't be read and were left as written."), findsOneWidget);

    final mobile = (await tester.runAsync(() => importMarkdownPage(
      filePath: mdFile.path,
      fileName: 'safety.md',
      bytes: Uint8List.fromList(utf8.encode(mdText)),
      allowSiblingImages: false,
    )))!;
    expect(mobile.images, isEmpty);
    expect(mobile.unreadablePictures, 9);
    expect(mobile.text, mdText);
    expect(launchCanvasPath(const []), isNull);
  });

  testWidgets('Page menu Save as .md exports the page through the picker callback', (tester) async {
    final dir = Directory.systemTemp.createTempSync('canvelis_md_ui_save_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final outPath = '${dir.path}/Exported.md';
    bool? sawHasPictures;

    core.newCanvas();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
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
        pickMarkdownSaveTarget: (suggestedName, {required hasPictures, initialDirectory}) async {
          sawHasPictures = hasPictures;
          expect(suggestedName, 'Wave notes.md');
          return MarkdownSaveFile(outPath);
        },
      ),
    ));
    await frames(tester);

    final id = core.addTypedPage(
      name: 'Wave notes',
      text: '# Wave notes\n\nSaved from menu.',
      images: const [],
      rect: [80, 90, 480, 360],
    )!;
    coreChanged(tester);
    await frames(tester);

    await openSettings(tester, id);
    await frames(tester);
    expect(find.text('Save as .md'), findsOneWidget);
    await tester.tap(find.text('Save as .md'));
    for (var i = 0; i < 40 && find.text('Saved Exported.md.').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await frames(tester);

    expect(sawHasPictures, isFalse);
    expect(File(outPath).readAsStringSync(), '# Wave notes\n\nSaved from menu.');
    expect(find.text('Saved Exported.md.'), findsOneWidget);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('step4 screenshots at ${width.toInt()}px', (tester) async {
      final view = Size(width, 800);
      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      await key(tester, LogicalKeyboardKey.keyT);
      await tester.tap(find.byKey(const ValueKey('text-choice-page')));
      await frames(tester);
      await keep(tester, 'step4-menu-${width.toInt()}');
      await key(tester, LogicalKeyboardKey.escape);

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final pageWidth = width < 500 ? 343.0 : 520.0;
      final id = core.addTypedPage(
        name: 'Wave notes',
        text: '# Period\n\nTime one cycle from peak to peak.\n\nThe period is T = 1/f.',
        images: const [],
        rect: [16, width < 500 ? 150 : 120, pageWidth, 360],
      )!;
      if (width < 500) core.floatEmbed(id: id);
      coreChanged(tester);
      await frames(tester);
      await openSettings(tester, id);
      await frames(tester);
      await keep(tester, 'step4-page-menu-${width.toInt()}');
    });
  }
}
