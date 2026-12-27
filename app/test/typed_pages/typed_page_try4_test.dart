import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/embeds/floating_layer.dart' show FloatingLayer;
import 'package:canvelis/embeds/visual_entry.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/library_results.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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

String _longPageWithTarget() => [
  '# Wave notes',
  for (var i = 1; i <= 26; i++)
    'Paragraph $i: Measure ten cycles carefully to reduce timing error when finding the period.',
  'Final reading mentions Zirconium clearly inside the last paragraph.',
].join('\n\n');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('search finds unsaved and saved pages under library-v5, filters Include pages, and scrolls floating hit into view', (tester) async {
    final scratch = Directory.systemTemp.createTempSync('canvelis_try4_search_');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final root = Directory('${scratch.path}/library')..createSync();
    final stale = Directory('${scratch.path}/library-v4')..createSync();
    File('${stale.path}/old').writeAsStringSync('stale');
    final canvasPath = '${root.path}/Notes.cnvl';
    final canvasId = List.filled(16, 7);
    final canvasIdHex = canvasId.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final longText = _longPageWithTarget();

    core.newCanvas();
    final pinnedId = core.addTypedPage(
      name: 'Pinned notes',
      text: 'Pinned page mentions Platinum once.',
      images: const [],
      rect: [40, 120, 320, 200],
    )!;
    final floatingId = core.addTypedPage(
      name: 'Long notes',
      text: longText,
      images: const [],
      rect: [420, 100, 400, 360],
    )!;
    core.floatEmbed(id: floatingId);
    final saved = (await tester.runAsync(() => core.saveDocument(canvasId: canvasId)))!;
    File(canvasPath).writeAsBytesSync(saved);

    core.keepTypedPage(
      id: pinnedId,
      text: 'Pinned page mentions Platinum and Rhodium unsaved.',
      images: const [],
      width: 320,
      height: 200,
    );

    final search = LibrarySearch(root.path, cache: scratch.path);
    addTearDown(search.dispose);
    expect(search.directory!.path, contains('library-v5'));

    final liveHits = (await tester.runAsync(() => search
        .query('Rhodium', canvasOnly: true, activePath: canvasPath, activeId: canvasIdHex)
        .expand((b) => b)
        .toList()))!;
    expect(liveHits.map((h) => h.kind), [SearchKind.page]);

    final coldHits = (await tester.runAsync(() => search.query('Zirconium').expand((b) => b).toList()))!;
    expect(coldHits, hasLength(1));
    expect(coldHits.single.kind, SearchKind.page);
    expect(coldHits.single.entry.name, 'Notes');
    expect(search.directory!.existsSync(), isTrue);

    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Column(children: [
          SearchFilters(excluded: const {}, change: (_) {}),
          LibraryRow(canvasOnly: true, hit: coldHits.single, selected: false, open: () {}),
          LibraryRow(hit: coldHits.single, selected: false, open: () {}),
        ]),
      ),
    ));
    expect(find.text('Page'), findsOneWidget);
    expect(find.text('Notes · Page'), findsOneWidget);
    await tester.tap(find.byTooltip('Search filters'));
    await frames(tester);
    expect(find.text('Include text boxes'), findsOneWidget);
    expect(find.text('Include pages'), findsOneWidget);

    core.changeTypedPage(
      id: pinnedId,
      text: 'Pinned page mentions Platinum once.',
      images: const [],
      width: 320,
      height: 200,
    );
    final floatingHit = LibraryHit(
      coldHits.single.entry,
      SearchKind.page,
      longText,
      longText.indexOf('Zirconium'),
      longText.indexOf('Zirconium') + 'Zirconium'.length,
      canvasId: canvasIdHex,
      revision: 'active',
      id: floatingId,
    );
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
        canvasIdHex: canvasIdHex,
        canvasPath: canvasPath,
        settings: DeviceSettings(canvasFolder: root.path, penPopupShown: true),
        initialHit: floatingHit,
      ),
    ));
    await frames(tester, 8);
    expect(field, findsOneWidget);
    final ctrl = tester.widget<TextField>(field).controller!;
    expect(ctrl.selection.textInside(ctrl.text), 'Zirconium');
    final scroll = tester.widget<SingleChildScrollView>(find.byKey(ValueKey('page-scroll-$floatingId'))).controller!;
    expect(scroll.hasClients, isTrue);
    expect(scroll.offset, greaterThan(0));
  });

  testWidgets('dragging a floating page to the edge preserves its size and Open wide', (tester) async {
    await openCanvas(tester, size: const Size(1280, 800), settings: const DeviceSettings(penPopupShown: true));
    final id = core.addTypedPage(
      name: 'Lab notes',
      text: '# Observations\n\nInitial line.',
      images: const [],
      rect: [200, 140, 420, 320],
    )!;
    core.floatEmbed(id: id);
    coreChanged(tester);
    await frames(tester);

    expect(pillOf(id), findsOneWidget);
    expect(gripOf(id), findsNothing);
    final before = tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
    await openPill(tester, id);
    expect(find.byTooltip('Open wide'), findsOneWidget);
    final after = tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
    expect(after.left, closeTo(before.left, 1.0));
    expect(after.top, closeTo(before.top, 1.0));
    expect(after.width, closeTo(before.width, 1.0));
    expect(after.height, closeTo(before.height, 1.0));
    final grip = gripOf(id);
    await tester.drag(grip, Offset(1 - tester.getCenter(grip).dx, 0));
    await settlePill(tester);
    final moved = tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
    expect(moved.left, lessThan(before.left));
    expect(moved.size, before.size);
    await openPill(tester, id);
    await tester.tap(pillButton(id, 'More'));
    await settlePill(tester);
    expect(find.byTooltip('Snap window'), findsNothing);
    expect(find.byTooltip('Open wide'), findsOneWidget);
  });

  testWidgets('copy area renders typed page words and inline pictures', (tester) async {
    await openCanvas(tester, size: const Size(1280, 800), settings: const DeviceSettings(penPopupShown: true));
    final png = await _makePng(tester, 240, 120, BrandTokens.light.ink);
    final assetId = await _registerPng(tester, png);
    core.addTypedPage(
      name: 'Area page',
      text: '# Period\n\nCopy these words.\n\n![wave](asset:$assetId)',
      images: [assetId],
      rect: [100, 120, 420, 360],
    );
    coreChanged(tester);
    await frames(tester);

    final snapshot = core.exportSnapshot(viewportW: 1280, viewportH: 800);
    final bytes = (await tester.runAsync(() => areaPng(
      snapshot,
      const Rect.fromLTWH(80, 100, 460, 400),
      HighlighterOverlap.blend,
      (_, _, _, _, _) => const Stream.empty(),
      const {},
    )))!;
    expect(bytes.length, greaterThan(500));

    final nonWhite = (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final rgba = (await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      var count = 0;
      for (var i = 0; i < rgba.lengthInBytes; i += 4) {
        if (rgba.getUint8(i) < 245 || rgba.getUint8(i + 1) < 245 || rgba.getUint8(i + 2) < 245) count++;
      }
      frame.image.dispose();
      codec.dispose();
      return count;
    }))!;
    expect(nonWhite, greaterThan(2000));
  });

  testWidgets('empty visual box wraps long errors up to three lines without overflow', (tester) async {
    await openCanvas(tester, size: const Size(820, 800), settings: const DeviceSettings(penPopupShown: true));
    core.addVisual(name: '', code: '', rect: const [200, 180, 360, 200]);
    coreChanged(tester);
    await frames(tester);
    final entry = tester.widget<VisualEntry>(find.byType(VisualEntry));
    const longError = 'The visual request failed because the server did not answer in time. Check your connection, confirm the model name in Settings, and try again.';
    entry.draft.codeError = longError;
    entry.draft.changed();
    await frames(tester);
    final text = tester.widget<Text>(find.text(longError));
    expect(text.maxLines, 3);
    expect(tester.takeException(), isNull);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('try-4 screenshots at ${width.toInt()}px', (tester) async {
      final size = Size(width, 800);
      final longText = _longPageWithTarget();
      final pageW = width < 500 ? 343.0 : 420.0;
      core.newCanvas();
      final searchId = core.addTypedPage(
        name: 'Wave notes',
        text: longText,
        images: const [],
        rect: [16, 100, pageW, 360],
      )!;
      core.floatEmbed(id: searchId);
      final hit = LibraryHit(
        SearchMatch(name: 'Notes', path: '/notes.cnvl', relativeParent: '', isFolder: false, modified: DateTime(2026)),
        SearchKind.page,
        longText,
        longText.indexOf('Zirconium'),
        longText.indexOf('Zirconium') + 'Zirconium'.length,
        canvasId: '07070707070707070707070707070707',
        revision: 'active',
        id: searchId,
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shotKey = GlobalKey();
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: CanvelisTheme.light(),
        builder: (_, child) => RepaintBoundary(key: shotKey, child: child!),
        home: CanvasScreen(
          key: ValueKey('search-$width'),
          inkLayer: false,
          canvasIdHex: '07070707070707070707070707070707',
          canvasPath: '/notes.cnvl',
          settings: const DeviceSettings(penPopupShown: true, floatingPaletteVisible: false),
          initialHit: hit,
        ),
      ));
      await frames(tester, 8);
      final folder = Platform.environment['TEXT_BOX_PICTURES'];
      if (folder != null) {
        final boundary = shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = (await tester.runAsync(() => boundary.toImage(pixelRatio: 1)))!;
        final png = (await tester.runAsync(() => img.toByteData(format: ui.ImageByteFormat.png)))!;
        img.dispose();
        File('$folder/search-hit-${width.toInt()}.png').writeAsBytesSync(png.buffer.asUint8List());
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await openCanvas(tester, size: size, settings: const DeviceSettings(penPopupShown: true, floatingPaletteVisible: false));
      await key(tester, LogicalKeyboardKey.keyP);
      await press(
        tester,
        Offset(width < 500 ? width * 0.35 : width * 0.7, width < 500 ? 520 : 240),
        to: Offset(width < 500 ? width * 0.65 : width * 0.85, width < 500 ? 600 : 380),
        kind: PointerDeviceKind.stylus,
      );
    });
  }

  testWidgets('pinning and floating commit active page typing instead of stranding edits', (tester) async {
    await openCanvas(tester, size: const Size(1280, 800), settings: const DeviceSettings(penPopupShown: true));
    final id = core.addTypedPage(
      name: 'Draft',
      text: '',
      images: const [],
      rect: [140, 120, 420, 240],
    )!;
    coreChanged(tester);
    await frames(tester);

    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);

    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tapAt(const Offset(260, 220));
    await frames(tester);
    expect(field, findsOneWidget);
    await type(tester, '# Draft\n\nPinned edit');
    tester.widget<FloatingLayer>(find.byType(FloatingLayer).first).onFloat!(id + 1);
    await frames(tester);
    expect(core.typedPage(id: id)!.text, isEmpty);
    expect(field, findsOneWidget);
    await pillAction(tester, id, 'Float on screen');
    await frames(tester);
    expect(field, findsNothing);
    expect(core.typedPage(id: id)!.text, '# Draft\n\nPinned edit');

    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('floating-picture-$id'))));
    await frames(tester);
    expect(field, findsOneWidget);
    await type(tester, '# Draft\n\nFloating edit');
    await pillAction(tester, id, 'Pin to canvas');
    await frames(tester);
    expect(field, findsNothing);
    expect(core.typedPage(id: id)!.text, '# Draft\n\nFloating edit');
  });
}
