import 'dart:io';
import 'dart:math' as math;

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

import '../test/support/app_folders.dart';
import '../test/support/pictures.dart';
import '../test/support/pump.dart';

Finder _recent(Finder matching) => find.descendant(
  of: find.byKey(const ValueKey('desk-recent-row')),
  matching: matching,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final folders = useAppFolders();

  testWidgets(
      'quick create, setup A3 landscape, cover import, persistence, canvas options, and pages lifecycle',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final samplePng = File('${folders.root.path}/cover.png')..writeAsBytesSync(await coverPng());
    String? nextPickedPath;

    final store = SettingsStore(directory: folders.settings.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: folders.canvases.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: folders.cache.path),
      trashStore: trashStore,
      journalDirectory: folders.journal.path,
      pickImageFile: () async => nextPickedPath,
    ));
    await pumpUntilFound(tester, find.byTooltip('New canvas'));

    await tester.tap(find.byTooltip('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    expect(find.byKey(const ValueKey('page-indicator-pill')), findsOneWidget);
    expect(find.text('1 / 1'), findsOneWidget);

    var frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    var pageRect = frame.pages.first.rectScreen;
    final midY = (pageRect[1] + pageRect[3]) * 0.5;
    final startX = (pageRect[0] + pageRect[2]) * 0.5;
    final overflowX = math.min(pageRect[2] + 60.0, 1080.0);
    await drawStroke(tester, Offset(startX, midY), Offset(overflowX, midY));
    expect(core.canUndo(), isTrue);
    frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    expect(frame.pages.first.hasOverflow, isTrue);

    if (frame.pages.first.rectScreen[2] > 980) {
      core.zoomAt(x: 590, y: 410, factor: 0.5);
      await settle(tester);
      frame = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero);
    }
    pageRect = frame.pages.first.rectScreen;
    final deskX = pageRect[2] + 50.0;
    final deskY = math.max(pageRect[1] + 80.0, 200.0);
    await drawStroke(tester, Offset(deskX, deskY), Offset(deskX + 40, deskY + 20));
    core.undo();
    expect(core.canUndo(), isFalse);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Recent'));
    await tester.tap(find.text('Recent'));
    await pumpUntilFound(tester, _recent(find.byKey(const ValueKey('tile-page-badge'))));
    expect(_recent(find.byKey(const ValueKey('tile-page-badge'))), findsOneWidget);

    final setup = find.byKey(const ValueKey('new-canvas-setup-button')).hitTestable();
    await pumpUntilFound(tester, setup);
    await tester.tap(setup);
    await pumpUntilFound(tester, find.byKey(const ValueKey('setup-title-field')));

    await tester.enterText(find.byKey(const ValueKey('setup-title-field')), 'Studio Notes');
    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await settle(tester);
    await tester.tap(find.text('Custom').last);
    await settle(tester);
    await tester.enterText(find.byKey(const ValueKey('setup-custom-width')), '25');
    await settle(tester);
    expect(find.byKey(const ValueKey('setup-custom-error')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await settle(tester);
    expect(find.text('297 × 420 mm'), findsOneWidget);
    await tester.tap(find.text('A3'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-orient-landscape')));
    await settle(tester);
    await tester.ensureVisible(find.byTooltip('Paper color'));
    await tester.tap(find.byTooltip('Paper color'));
    await settle(tester);
    await tester.tap(find.bySemanticsLabel('Paper color Dark charcoal'));
    await settle(tester);
    await tester.tap(find.text('Grid'));
    await settle(tester);

    await tester.tap(find.byKey(const ValueKey('setup-tab-cover')));
    await settle(tester);
    nextPickedPath = samplePng.path;
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await pumpUntilFound(tester, find.byTooltip('Imported cover'));
    expect(find.byTooltip('Imported cover'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    final info = core.canvasSpaceInfo();
    expect(info.pageWidthMm, closeTo(420.0, 0.5));
    expect(info.pageHeightMm, closeTo(297.0, 0.5));
    expect(info.cover.hasCover, isTrue);
    expect(info.cover.imageAssetId, isNotNull);
    expect(info.defaultPaper.paperColor, 0xFF23262E);
    expect(info.defaultPaper.pattern, core.PaperPattern.grid);

    await tester.tap(find.byTooltip('Pen'));
    await settle(tester);
    expect(find.byTooltip('White'), findsOneWidget);
    await tester.tap(find.byTooltip('White'));
    await settle(tester);
    await tester.tap(find.byTooltip('Pen'));
    await settle(tester);

    await drawStroke(tester, const Offset(520, 400), const Offset(640, 400));
    expect(core.canUndo(), isTrue);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Recent'));
    await tester.tap(find.text('Recent'));
    await pumpUntilFound(tester, _recent(find.text('Studio Notes')));
    await settle(tester);
    await tester.tap(_recent(find.text('Studio Notes')));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    final reopened = core.canvasSpaceInfo();
    expect(reopened.pageWidthMm, closeTo(420.0, 0.5));
    expect(reopened.cover.hasCover, isTrue);
    expect(reopened.cover.imageAssetId, isNotNull);
    expect(core.imageAssetBytes(assetId: reopened.cover.imageAssetId!), isNotNull);
    expect(reopened.defaultPaper.paperColor, 0xFF23262E);

    await tester.tap(find.byTooltip('More'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-section-paper')));
    await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
    expect(find.text('Canvas space'), findsOneWidget);
    expect(find.textContaining('A3 Landscape'), findsOneWidget);

    expect(find.text('Zoom range'), findsOneWidget);
    expect(find.text('1/10× to 16×'), findsOneWidget);
    expect(find.byKey(const ValueKey('infinite-zoom-switch')), findsNothing);
    expect(core.canvasSpaceInfo().infiniteZoom, isFalse);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    await tester.tap(find.byKey(const ValueKey('pages-add-end-button')));
    await settle(tester);
    expect(core.listPages().length, 2);

    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await settle(tester);
    await tester.tap(find.text('Duplicate'));
    await settle(tester);
    expect(core.listPages().length, 3);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byTooltip('More'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-section-paper')));
    await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('paper-scope-current')));
    await tester.tap(find.byKey(const ValueKey('paper-scope-current')));
    await tester.tap(find.text('Lined'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('paper-scope-all')));
    await tester.tap(find.text('Dotted'));
    await settle(tester);
    expect(core.listPages().every((p) => p.paper.pattern == core.PaperPattern.dotted), isTrue);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    core.jumpToPage(index: 0, fitMode: 1);
    await settle(tester);
    expect(core.saveBookmark(name: 'Chap 1'), isNull);
    final movedPageId = core.listPages()[0].pageId;

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    await tester.tap(find.byKey(const ValueKey('page-menu-0')));
    await settle(tester);
    await tester.tap(find.text('Move down'));
    await settle(tester);
    expect(core.listPages()[1].pageId, movedPageId);
    expect(core.jumpToBookmark(index: 0), isTrue);
    expect(core.canvasSpaceInfo().activePageIndex, 1);

    await tester.tap(find.byKey(const ValueKey('page-menu-2')));
    await settle(tester);
    await tester.tap(find.text('Delete'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await settle(tester);
    await tester.tap(find.text('Delete'));
    await settle(tester);
    expect(core.listPages().length, 1);
    expect(find.text('A Pages canvas keeps at least 1 page.'), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byTooltip('Undo'));
    await settle(tester);
    expect(core.listPages().length, 2);

    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await settle(tester);
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await settle(tester);
    expect(find.text('2 / 2'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    final fitWidth = find.text('Fit width').hitTestable();
    await pumpUntilFound(tester, fitWidth);
    await tester.tap(fitWidth);
    await pumpUntilGone(tester, find.text('Fit width'));
    await settle(tester);

    core.jumpToPage(index: 1, fitMode: 1);
    await settle(tester);

    await tester.tap(find.byTooltip('Hand'));
    await settle(tester);
    final beforeHand = core.navigationRevision();
    final handDrag = await tester.startGesture(
      const Offset(590, 620),
      kind: PointerDeviceKind.mouse,
    );
    await handDrag.moveBy(const Offset(0, -180));
    await settle(tester);
    expect(core.navigationRevision(), isNot(beforeHand));
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    await handDrag.up();
    await settle(tester);
    expect(core.listPages().length, 2);
    core.jumpToPage(index: 1, fitMode: 1);
    await settle(tester);

    final cancelPull = await tester.startGesture(
      const Offset(590, 620),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await cancelPull.moveBy(const Offset(0, -45));
    await settle(tester);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsOneWidget);
    expect(find.text('Release to add page'), findsNothing);
    await cancelPull.up();
    await settle(tester);
    expect(core.listPages().length, 2);

    final commitPull = await tester.startGesture(
      const Offset(590, 620),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await commitPull.moveBy(const Offset(0, -180));
    await settle(tester);
    expect(find.text('Release to add page'), findsOneWidget);
    await commitPull.up();
    await settle(tester);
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

    final store = SettingsStore(directory: folders.settings.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: folders.canvases.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: folders.cache.path),
      trashStore: trashStore,
      journalDirectory: folders.journal.path,
    ));
    await pumpUntilFound(tester, find.byKey(const ValueKey('new-canvas-setup-button')));

    final setup = find.byKey(const ValueKey('new-canvas-setup-button')).hitTestable();
    await pumpUntilFound(tester, setup);
    await tester.tap(setup);
    await pumpUntilFound(tester, find.byKey(const ValueKey('setup-title-field')));
    await tester.enterText(find.byKey(const ValueKey('setup-title-field')), 'Endless Dotted');
    await tester.tap(find.byKey(const ValueKey('setup-space-infinite')));
    await settle(tester);
    await tester.tap(find.text('Dotted'));
    await settle(tester);
    final infiniteZoom = find.byKey(const ValueKey('setup-infinite-zoom-switch'));
    await tester.ensureVisible(infiniteZoom);
    await tester.tap(infiniteZoom);
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    expect(find.byKey(const ValueKey('page-indicator-pill')), findsNothing);
    final infPull = await tester.startGesture(
      const Offset(590, 700),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await infPull.moveBy(const Offset(0, -160));
    await settle(tester);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    await infPull.up();
    await settle(tester);

    await tester.tap(find.byTooltip('More'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-section-paper')));
    await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
    expect(find.text('Infinite space'), findsOneWidget);
    expect(find.text('Infinite'), findsOneWidget);
    expect(core.canvasSpaceInfo().infiniteZoom, isTrue);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    for (var i = 0; i < 8; i++) {
      core.zoomAt(x: 590, y: 410, factor: 0.25);
    }
    await settle(tester);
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
    await settle(tester);
    final zoomInReadout = core.zoomReadout();
    expect(zoomInReadout.contains('%'), isFalse);
    expect(zoomInReadout.contains('×'), isTrue);
    final inPattern = core.frame(width: 1180, height: 820, frameIntervalUs: BigInt.zero).infinitePattern!;
    expect(inPattern.fineSpacingPx, greaterThan(0));
    expect(inPattern.coarseSpacingPx / inPattern.fineSpacingPx, closeTo(4.0, 0.01));
    expect(inPattern.fineAlpha, inInclusiveRange(0.0, 1.0));

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Recent'));
    await tester.tap(find.text('Recent'));
    await pumpUntilFound(tester, _recent(find.byKey(const ValueKey('tile-infinite-badge'))));
    expect(_recent(find.byKey(const ValueKey('tile-infinite-badge'))), findsOneWidget);

    await pumpUntilFound(tester, setup);
    await tester.tap(setup);
    await pumpUntilFound(tester, find.byKey(const ValueKey('setup-space-pages')));
    await tester.tap(find.byKey(const ValueKey('setup-space-pages')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvas at $size');
      await tester.ensureVisible(find.byTooltip('Hand'));
      await tester.pump();
      final hand = find.byTooltip('Hand').hitTestable();
      expect(hand, findsOneWidget, reason: 'Hand is reachable at $size');
      await tester.tap(hand);
      await settle(tester);
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);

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
      await pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
      await settle(tester);
      await tester.tap(find.byTooltip('Close'));
      await pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

      await tester.tap(find.byTooltip('More'));
      await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-section-paper')));
      await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
      await pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
      await settle(tester);
      await tester.tap(find.byTooltip('Close'));
      await pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));
    }

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
