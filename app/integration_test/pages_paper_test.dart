import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:canvelis/screens/canvas_dock.dart';

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 120 && finder.evaluate().isEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Future<void> _pumpUntilGone(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 120 && finder.evaluate().isNotEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _drawStroke(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.up();
  await _settle(tester);
}

Future<Uint8List> _samplePngBytes() async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 16, 16));
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 0, 16, 16),
    ui.Paint()..color = const ui.Color(0xFF2E5C9A),
  );
  canvas.drawCircle(
    const ui.Offset(8, 8),
    5,
    ui.Paint()..color = const ui.Color(0xFFF5C518),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(16, 16);
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  picture.dispose();
  return bytes.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  late Directory root;
  late Directory canvasRoot;
  late Directory settingsDir;
  late Directory cacheDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-pages-int-');
    canvasRoot = Directory('${root.path}/Canvases')..createSync();
    settingsDir = Directory('${root.path}/settings')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    journalDir = Directory('${root.path}/journal')..createSync();
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  testWidgets(
      'quick create, setup A3 landscape, cover import, persistence, canvas options, and pages lifecycle',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final samplePng = File('${root.path}/cover.png')..writeAsBytesSync(await _samplePngBytes());
    String? nextPickedPath;

    final store = SettingsStore(directory: settingsDir.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: canvasRoot.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: cacheDir.path),
      trashStore: trashStore,
      journalDirectory: journalDir.path,
      pickImageFile: () async => nextPickedPath,
    ));
    await _pumpUntilFound(tester, find.byTooltip('New canvas'));

    await tester.tap(find.byTooltip('New canvas'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    expect(find.byKey(const ValueKey('page-indicator-pill')), findsOneWidget);
    expect(find.text('1 / 1'), findsOneWidget);

    var frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    var pageRect = frame.pages.first.rectScreen;
    final midY = (pageRect[1] + pageRect[3]) * 0.5;
    final startX = (pageRect[0] + pageRect[2]) * 0.5;
    final overflowX = math.min(pageRect[2] + 60.0, 1080.0);
    await _drawStroke(tester, Offset(startX, midY), Offset(overflowX, midY));
    expect(core.canUndo(), isTrue);
    frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    expect(frame.pages.first.hasOverflow, isTrue);

    if (frame.pages.first.rectScreen[2] > 980) {
      core.zoomAt(x: 590, y: 410, factor: 0.5);
      await _settle(tester);
      frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    }
    pageRect = frame.pages.first.rectScreen;
    final deskX = pageRect[2] + 50.0;
    final deskY = math.max(pageRect[1] + 80.0, 200.0);
    await _drawStroke(tester, Offset(deskX, deskY), Offset(deskX + 40, deskY + 20));
    core.undo();
    expect(core.canUndo(), isFalse);

    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('tile-page-badge')));
    expect(find.byKey(const ValueKey('tile-page-badge')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('setup-title-field')));

    await tester.enterText(find.byKey(const ValueKey('setup-title-field')), 'Studio Notes');
    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await _settle(tester);
    await tester.tap(find.text('Custom').last);
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('setup-custom-width')), '25');
    await _settle(tester);
    expect(find.byKey(const ValueKey('setup-custom-error')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await _settle(tester);
    await tester.tap(find.text('A3 (297 × 420 mm)').last);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-orient-landscape')));
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel('Paper color Dark charcoal'));
    await _settle(tester);
    await tester.tap(find.text('Grid'));
    await _settle(tester);

    await tester.tap(find.byKey(const ValueKey('setup-tab-cover')));
    await _settle(tester);
    nextPickedPath = samplePng.path;
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await _pumpUntilFound(tester, find.byTooltip('Imported cover'));
    expect(find.byTooltip('Imported cover'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    final info = core.canvasSpaceInfo();
    expect(info.pageWidthMm, closeTo(420.0, 0.5));
    expect(info.pageHeightMm, closeTo(297.0, 0.5));
    expect(info.cover.hasCover, isTrue);
    expect(info.cover.imageAssetId, isNotNull);
    expect(info.defaultPaper.paperColor, 0xFF23262E);
    expect(info.defaultPaper.pattern, core.PaperPattern.grid);

    await tester.tap(find.byTooltip('Pen'));
    await _settle(tester);
    expect(find.byTooltip('White'), findsOneWidget);
    await tester.tap(find.byTooltip('White'));
    await _settle(tester);
    await tester.tap(find.byTooltip('Pen'));
    await _settle(tester);

    await _drawStroke(tester, const Offset(520, 400), const Offset(640, 400));
    expect(core.canUndo(), isTrue);

    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.text('Studio Notes'));
    await _settle(tester);
    await tester.tap(find.text('Studio Notes'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    final reopened = core.canvasSpaceInfo();
    expect(reopened.pageWidthMm, closeTo(420.0, 0.5));
    expect(reopened.cover.hasCover, isTrue);
    expect(reopened.cover.imageAssetId, isNotNull);
    expect(core.imageAssetBytes(assetId: reopened.cover.imageAssetId!), isNotNull);
    expect(reopened.defaultPaper.paperColor, 0xFF23262E);

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
    await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
    expect(find.text('Space: Pages'), findsOneWidget);
    expect(find.textContaining('A3 Landscape'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('infinite-zoom-switch')));
    await _settle(tester);
    expect(core.canvasSpaceInfo().infiniteZoom, isTrue);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    for (var i = 0; i < 16; i++) {
      core.zoomAt(x: 590, y: 410, factor: 2.0);
    }
    await _settle(tester);
    final deepReadout = core.zoomReadout();
    expect(deepReadout.contains('%'), isFalse);
    expect(deepReadout.contains('×'), isTrue);

    await _drawStroke(tester, const Offset(560, 410), const Offset(620, 410));

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
    await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('infinite-zoom-switch')));
    await tester.tap(find.byKey(const ValueKey('infinite-zoom-switch')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('infinite-zoom-blocked-banner')), findsOneWidget);
    expect(core.canvasSpaceInfo().infiniteZoom, isTrue);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    await tester.tap(find.byTooltip('Undo'));
    await _settle(tester);
    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
    await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('infinite-zoom-switch')));
    await tester.tap(find.byKey(const ValueKey('infinite-zoom-switch')));
    await _settle(tester);
    expect(core.canvasSpaceInfo().infiniteZoom, isFalse);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    await tester.tap(find.byKey(const ValueKey('pages-add-end-button')));
    await _settle(tester);
    expect(core.listPages().length, 2);

    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await _settle(tester);
    await tester.tap(find.text('Duplicate'));
    await _settle(tester);
    expect(core.listPages().length, 3);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
    await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('paper-scope-current')));
    await tester.tap(find.byKey(const ValueKey('paper-scope-current')));
    await tester.tap(find.text('Lined'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('paper-scope-all')));
    await tester.tap(find.text('Dotted'));
    await _settle(tester);
    expect(core.listPages().every((p) => p.paper.pattern == core.PaperPattern.dotted), isTrue);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    core.jumpToPage(index: 0, fitMode: 1);
    await _settle(tester);
    expect(core.saveBookmark(name: 'Chap 1'), isNull);
    final movedPageId = core.listPages()[0].pageId;

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    await tester.tap(find.byKey(const ValueKey('page-menu-0')));
    await _settle(tester);
    await tester.tap(find.text('Move down'));
    await _settle(tester);
    expect(core.listPages()[1].pageId, movedPageId);
    expect(core.jumpToBookmark(index: 0), isTrue);
    expect(core.canvasSpaceInfo().activePageIndex, 1);

    await tester.tap(find.byKey(const ValueKey('page-menu-2')));
    await _settle(tester);
    await tester.tap(find.text('Delete'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await _settle(tester);
    await tester.tap(find.text('Delete'));
    await _settle(tester);
    expect(core.listPages().length, 1);
    expect(find.text('A Pages canvas keeps at least 1 page.'), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byTooltip('Undo'));
    await _settle(tester);
    expect(core.listPages().length, 2);

    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await _settle(tester);
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await _settle(tester);
    expect(find.text('2 / 2'), findsOneWidget);

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-fit-width')));
    await tester.tap(find.byKey(const ValueKey('more-fit-width')));
    await _settle(tester);

    core.jumpToPage(index: 1, fitMode: 1);
    await _settle(tester);

    final cancelPull = await tester.startGesture(
      const Offset(590, 620),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await cancelPull.moveBy(const Offset(0, -45));
    await _settle(tester);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsOneWidget);
    expect(find.text('Release to add page'), findsNothing);
    await cancelPull.up();
    await _settle(tester);
    expect(core.listPages().length, 2);

    final commitPull = await tester.startGesture(
      const Offset(590, 720),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await commitPull.moveBy(const Offset(0, -160));
    await _settle(tester);
    expect(find.text('Release to add page'), findsOneWidget);
    await commitPull.up();
    await _settle(tester);
    expect(core.listPages().length, 3);
    expect(find.text('3 / 3'), findsOneWidget);

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('infinite space adaptive octave patterns, zoom notation, and 4-size layout check',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: settingsDir.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: canvasRoot.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: cacheDir.path),
      trashStore: trashStore,
      journalDirectory: journalDir.path,
    ));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('new-canvas-setup-button')));

    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('setup-title-field')));
    await tester.enterText(find.byKey(const ValueKey('setup-title-field')), 'Endless Dotted');
    await tester.tap(find.byKey(const ValueKey('setup-space-infinite')));
    await _settle(tester);
    await tester.tap(find.text('Dotted'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    expect(find.byKey(const ValueKey('page-indicator-pill')), findsNothing);
    final infPull = await tester.startGesture(
      const Offset(590, 700),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await infPull.moveBy(const Offset(0, -160));
    await _settle(tester);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    await infPull.up();
    await _settle(tester);

    for (var i = 0; i < 8; i++) {
      core.zoomAt(x: 590, y: 410, factor: 0.25);
    }
    await _settle(tester);
    final clampedReadout = core.zoomReadout();
    expect(clampedReadout.contains('%'), isFalse);
    expect(clampedReadout.contains('×'), isTrue);

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
    await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('infinite-zoom-switch')));
    expect(find.text('Space: Infinite space'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('infinite-zoom-switch')));
    await _settle(tester);
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    for (var i = 0; i < 8; i++) {
      core.zoomAt(x: 590, y: 410, factor: 0.25);
    }
    await _settle(tester);
    final zoomOutReadout = core.zoomReadout();
    expect(zoomOutReadout.contains('%'), isFalse);
    expect(zoomOutReadout.contains('×'), isTrue);
    final outPattern = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero).infinitePattern!;
    expect(outPattern.fineSpacingPx, greaterThan(0));
    expect(outPattern.coarseSpacingPx / outPattern.fineSpacingPx, closeTo(4.0, 0.01));
    expect(outPattern.fineAlpha, inInclusiveRange(0.0, 1.0));

    core.home();
    for (var i = 0; i < 20; i++) {
      core.zoomAt(x: 590, y: 410, factor: 2.0);
    }
    await _settle(tester);
    final zoomInReadout = core.zoomReadout();
    expect(zoomInReadout.contains('%'), isFalse);
    expect(zoomInReadout.contains('×'), isTrue);
    final inPattern = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero).infinitePattern!;
    expect(inPattern.fineSpacingPx, greaterThan(0));
    expect(inPattern.coarseSpacingPx / inPattern.fineSpacingPx, closeTo(4.0, 0.01));
    expect(inPattern.fineAlpha, inInclusiveRange(0.0, 1.0));

    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('tile-infinite-badge')));
    expect(find.byKey(const ValueKey('tile-infinite-badge')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('setup-space-pages')));
    await tester.tap(find.byKey(const ValueKey('setup-space-pages')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvas at $size');

      final pillFinder = find.byKey(const ValueKey('page-indicator-pill'));
      expect(pillFinder, findsOneWidget);
      final pillRect = tester.getRect(pillFinder);
      final topBarRect = tester.getRect(
        find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first,
      );
      final dockRect = tester.getRect(find.byType(CanvasDock));
      final mmRect = tester.getRect(find.byKey(const ValueKey('minimap-card')));
      expect(pillRect.overlaps(topBarRect), isFalse, reason: 'Pill vs TopBar at $size');
      expect(pillRect.overlaps(dockRect), isFalse, reason: 'Pill vs Dock at $size');
      expect(pillRect.overlaps(mmRect), isFalse, reason: 'Pill vs Minimap at $size');

      await tester.tap(pillFinder);
      await _pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
      await _settle(tester);
      await tester.tap(find.byTooltip('Close'));
      await _pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

      await tester.tap(find.byTooltip('More'));
      await _pumpUntilFound(tester, find.byKey(const ValueKey('more-canvas-options')));
      await tester.tap(find.byKey(const ValueKey('more-canvas-options')));
      await _pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
      await _settle(tester);
      await tester.tap(find.byTooltip('Close'));
      await _pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));
    }

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
