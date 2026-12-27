import 'dart:io';

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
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
import 'package:canvelis/screens/instant_dropdown.dart';

import '../test/support/app_folders.dart';
import '../test/support/pump.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final folders = useAppFolders();

  testWidgets(
      'minimap navigation, Previous view, bookmarks, Fit all, Options, locks, and 5 sizes work in Linux app',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: folders.settings.path);
    final trashStore = TrashStore();
    final canvasLink = Link('${folders.root.path}/Canvas link')..createSync(folders.canvases.path);
    final settings = DeviceSettings(canvasFolder: canvasLink.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: folders.cache.path),
      trashStore: trashStore,
      journalDirectory: folders.journal.path,
    ));
    await pumpUntilFound(tester, find.byTooltip('New canvas'));

    await tester.tap(find.byTooltip('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);

    for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
      tester.view.physicalSize = size;
      await settle(tester);
      final title = find.text('Untitled canvas');
      await tester.tap(title, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(title, kind: PointerDeviceKind.mouse);
      await pumpUntilFound(tester, find.text('Rename canvas'));
      expect(tester.takeException(), isNull, reason: 'Rename dialog at $size');
      await tester.tap(find.text('Cancel'));
      await pumpUntilGone(tester, find.text('Rename canvas'));
    }

    tester.view.physicalSize = const Size(1180, 820);
    await settle(tester);
    final title = find.text('Untitled canvas');
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await pumpUntilFound(tester, find.widgetWithText(TextField, 'Canvas name'));
    await tester.enterText(find.widgetWithText(TextField, 'Canvas name'), 'Studio notes');
    await tester.tap(find.text('Rename'));
    await pumpUntilGone(tester, find.text('Rename canvas'));
    await settle(tester);
    expect(find.text('Studio notes'), findsOneWidget);
    expect(File('${folders.canvases.path}/Studio notes.cnvl').existsSync(), isTrue);
    expect(File('${folders.canvases.path}/Untitled canvas.cnvl').existsSync(), isFalse);
    expect((await store.load()).recent.first.path, 'Studio notes.cnvl');

    await drawStroke(tester, const Offset(480, 320), const Offset(700, 320));
    expect(core.canUndo(), isTrue);

    final surface = find.byKey(const ValueKey('minimap-surface'));
    expect(surface, findsOneWidget);
    final mmRect = tester.getRect(surface);
    final slide = await tester.startGesture(
      mmRect.centerRight - const Offset(30, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 120));
    await slide.moveTo(mmRect.bottomRight - const Offset(16, 16));
    await tester.pump(const Duration(milliseconds: 24));
    await slide.up();
    await settle(tester);

    expect(core.canViewBack(), isTrue);
    expect(find.text('Return'), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await settle(tester);
    expect(core.canViewBack(), isFalse);

    await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
    await pumpUntilFound(tester, find.byTooltip('Bookmark this view'));
    await tester.tap(find.byTooltip('Bookmark this view'));
    await settle(tester);
    await tester.tap(find.byTooltip('Rename Bookmark 1'));
    await tester.tapAt(tester.getCenter(find.byType(CanvasScreen)));
    await pumpUntilFound(tester, find.byKey(const ValueKey('bookmark-name-field')));
    await tester.enterText(find.byKey(const ValueKey('bookmark-name-field')), 'Lecture 1');
    await tester.tap(find.byKey(const ValueKey('bookmark-save-button')));
    await pumpUntilGone(tester, find.byKey(const ValueKey('bookmark-name-field')));

    await tester.tap(find.byTooltip('Close'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('minimap-expand')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('minimap-expanded-card')));
    expect(find.text('Lecture 1'), findsOneWidget);
    await tester.tap(find.text('Fit all'));
    await settle(tester);
    await tester.tap(find.text('Lecture 1'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('minimap-expanded-card')));

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilGone(tester, find.byType(CanvasScreen));
    await pumpUntilFound(tester, find.text('Recent'));
    await tester.tap(find.text('Recent'));
    final recentCanvas = find.descendant(
      of: find.byKey(const ValueKey('desk-recent-row')),
      matching: find.text('Studio notes'),
    );
    await pumpUntilFound(tester, recentCanvas);
    await tester.tap(recentCanvas);
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await settle(tester);
    expect(core.bookmarks().map((b) => b.name), ['Lecture 1']);

    await tester.tap(find.byTooltip('More'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-body-view')));
    expect(find.byKey(const ValueKey('bookmark-name-field')), findsNothing);
    expect(find.text('Fit everything'), findsNothing);
    final position = find.byKey(const ValueKey('canvas-tool-position'));
    final canvasId = tester.widget<CanvasScreen>(find.byType(CanvasScreen)).canvasIdHex!;
    expect(find.descendant(of: position, matching: find.text('Default')), findsOneWidget);
    await tester.tap(position);
    await settle(tester);
    await tester.tap(find.text('Right').last);
    await settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.right);
    expect((await store.load()).perCanvasPositions[canvasId], ToolPosition.right);
    await tester.tap(position);
    await settle(tester);
    await tester.tap(find.text('Default').hitTestable().last);
    await settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.bottom);
    expect((await store.load()).perCanvasPositions.containsKey(canvasId), isFalse);
    await tester.tap(position);
    await settle(tester);
    await tester.tap(find.text('Top').last);
    await settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.top);
    await tester.tap(find.text('Lock zoom'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.text('Lock pan'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('inspector')));

    expect(find.text('View locked'), findsOneWidget);
    final lockedZoom = core.zoomReadout();
    Future<void> zoom() async {
      await tester.sendEventToBinding(const PointerScrollEvent(position: Offset(400, 400), scrollDelta: Offset(0, -240)));
      await settle(tester);
    }
    await zoom();
    expect(core.zoomReadout(), lockedZoom);
    await tester.tap(find.text('Unlock'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('view-lock-pill')));
    await zoom();
    expect(core.zoomReadout(), isNot(lockedZoom));

    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
      Size(1600, 1000),
    ]) {
      tester.view.physicalSize = size;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvas at $size');

      final dockRect = tester.getRect(find.byType(CanvasDock));
      final options = tester.getRect(find.byTooltip('More'));
      expect(dockRect.top, size.width < 1600 ? options.bottom + 8 : options.top, reason: 'Top dock place at $size');
      expect(find.byTooltip('Pen').hitTestable(), findsOneWidget, reason: 'Pen at $size');
      final mmCardRect = tester.getRect(find.byKey(const ValueKey('minimap-card')));
      expect(mmCardRect.overlaps(dockRect), isFalse, reason: 'Overlap at $size');
      expect(mmCardRect.right <= size.width && mmCardRect.bottom <= size.height, isTrue);

      await tester.tap(find.byKey(const ValueKey('minimap-expand')));
      await pumpUntilFound(tester, find.byKey(const ValueKey('minimap-expanded-card')));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Expanded map at $size');
      await tester.tap(find.byKey(const ValueKey('minimap-collapse')));
      await pumpUntilGone(tester, find.byKey(const ValueKey('minimap-expanded-card')));

      await tester.tap(find.byTooltip('More'));
      final inspector = find.byKey(const ValueKey('inspector'));
      await pumpUntilFound(tester, inspector);
      await settle(tester);
      final canvasPoint = Offset(size.width * 0.25, size.height * 0.2);
      expect(tester.getRect(inspector).contains(canvasPoint), isFalse);
      await tester.tapAt(canvasPoint,
          kind: size.width < 1000 ? PointerDeviceKind.touch : PointerDeviceKind.mouse);
      await pumpUntilGone(tester, inspector);
      expect(inspector, findsNothing, reason: 'Outside press dismisses Settings at $size');
    }

    await tester.tap(find.byTooltip('More'));
    final minimapSetting = find.byKey(const ValueKey('Minimap'));
    await pumpUntilFound(tester, minimapSetting);
    await tester.ensureVisible(minimapSetting);
    await tester.tap(minimapSetting);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.tap(find.text('Off').last);
    await tester.pump(const Duration(milliseconds: 250));
    await settle(tester);
    await tester.tap(find.byTooltip('Close'));
    await settle(tester);
    expect(find.byKey(const ValueKey('minimap-card')), findsNothing);
    expect((await store.load()).minimapVisible, isFalse);

    await tester.tap(find.byTooltip('More'));
    await settle(tester);
    Future<void> choose(Finder dropdown, String value) async {
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await settle(tester);
      await tester.tap(find.text(value).hitTestable().last);
      await settle(tester);
    }

    await choose(find.byKey(const ValueKey('canvas-tool-position')), 'Right');
    await choose(minimapSetting, 'Top left');
    final gaugeSetting = find.byKey(const ValueKey('Zoom gauge'));
    expect(tester.widget<InstantDropdown<ZoomGaugePosition>>(gaugeSetting).value,
        ZoomGaugePosition.left);
    expect(tester.widget<InstantDropdown<ZoomGaugePosition>>(gaugeSetting).items
        .singleWhere((item) => item.value == ZoomGaugePosition.right).enabled, isFalse);
    await choose(gaugeSetting, 'Off');
    await choose(find.byKey(const ValueKey('Layout')), 'Auto-hide');
    await pumpUntilGone(tester, find.byKey(const ValueKey('inspector')));

    final display = await store.load();
    expect(display.minimapVisible, isTrue);
    expect(display.minimapCorner, MinimapPosition.topLeft);
    expect(display.zoomGaugePosition, ZoomGaugePosition.off);
    expect(display.keepHeaderHidden, isTrue);
    expect(find.byKey(const ValueKey('depth-gauge')), findsNothing);
    final topLeftMap = tester.getRect(find.byKey(const ValueKey('minimap-card')));
    expect(topLeftMap.left, lessThan(30));
    expect(topLeftMap.top, lessThan(100));

    final more = find.byTooltip('More').hitTestable();
    final back = find.byTooltip('Back').hitTestable();
    expect(more, findsOneWidget);
    expect(back, findsOneWidget);
    await drawStroke(tester, const Offset(480, 320), const Offset(700, 320));
    await settle(tester);
    expect(more, findsNothing);
    expect(back, findsNothing);
    await tester.tap(find.bySemanticsLabel('Show Canvas settings'));
    await settle(tester);
    expect(more, findsOneWidget);
    expect(back, findsNothing);
    await tester.tap(find.bySemanticsLabel('Show Back'));
    await settle(tester);
    expect(back, findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
