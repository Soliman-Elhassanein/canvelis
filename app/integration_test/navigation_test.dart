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
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/instant_dropdown.dart';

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
  await tester.pump(const Duration(milliseconds: 16));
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
    root = await Directory.systemTemp.createTemp('canvelis-nav-int-');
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
      'minimap navigation, Previous view, bookmarks, Fit all, Options, locks, and 4 sizes work in Linux app',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: settingsDir.path);
    final trashStore = TrashStore();
    final canvasLink = Link('${root.path}/Canvas link')..createSync(canvasRoot.path);
    final settings = DeviceSettings(canvasFolder: canvasLink.path, penPopupShown: true);
    await store.save(settings);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: cacheDir.path),
      trashStore: trashStore,
      journalDirectory: journalDir.path,
    ));
    await _pumpUntilFound(tester, find.byTooltip('New canvas'));

    await tester.tap(find.byTooltip('New canvas'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);

    for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
      tester.view.physicalSize = size;
      await _settle(tester);
      final title = find.text('Untitled canvas');
      await tester.tap(title, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(title, kind: PointerDeviceKind.mouse);
      await _pumpUntilFound(tester, find.text('Rename canvas'));
      expect(tester.takeException(), isNull, reason: 'Rename dialog at $size');
      await tester.tap(find.text('Cancel'));
      await _pumpUntilGone(tester, find.text('Rename canvas'));
    }

    tester.view.physicalSize = const Size(1180, 820);
    await _settle(tester);
    final title = find.text('Untitled canvas');
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await _pumpUntilFound(tester, find.widgetWithText(TextField, 'Canvas name'));
    await tester.enterText(find.widgetWithText(TextField, 'Canvas name'), 'Studio notes');
    await tester.tap(find.text('Rename'));
    await _pumpUntilGone(tester, find.text('Rename canvas'));
    await _settle(tester);
    expect(find.text('Studio notes'), findsOneWidget);
    expect(File('${canvasRoot.path}/Studio notes.cnvl').existsSync(), isTrue);
    expect(File('${canvasRoot.path}/Untitled canvas.cnvl').existsSync(), isFalse);
    expect((await store.load()).recent.first.path, 'Studio notes.cnvl');

    await _drawStroke(tester, const Offset(480, 320), const Offset(700, 320));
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
    await _settle(tester);

    expect(core.canViewBack(), isTrue);
    expect(find.text('Return'), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await _settle(tester);
    expect(core.canViewBack(), isFalse);

    await tester.tap(find.byTooltip('Add bookmark'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('bookmark-name-field')));
    await tester.enterText(find.byKey(const ValueKey('bookmark-name-field')), 'Lecture 1');
    await tester.tap(find.byKey(const ValueKey('bookmark-save-button')));
    await _pumpUntilFound(tester, find.text('Lecture 1'));
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('bookmark-name-field')));

    await tester.tap(find.byKey(const ValueKey('minimap-expand')));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('minimap-expanded-card')));
    expect(find.text('Lecture 1'), findsOneWidget);
    await tester.tap(find.text('Fit all'));
    await _settle(tester);
    await tester.tap(find.text('Lecture 1'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('minimap-expanded-card')));

    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilGone(tester, find.byType(CanvasScreen));
    final recentCanvas = find.descendant(
      of: find.byKey(const ValueKey('desk-recent-row')),
      matching: find.text('Studio notes'),
    );
    await _pumpUntilFound(tester, recentCanvas);
    await tester.tap(recentCanvas);
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _settle(tester);
    expect(core.bookmarks().map((b) => b.name), ['Lecture 1']);

    await tester.tap(find.byTooltip('More'));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('inspector-body-view')));
    expect(find.byKey(const ValueKey('bookmark-name-field')), findsNothing);
    expect(find.text('Fit everything'), findsNothing);
    final position = find.byKey(const ValueKey('canvas-tool-position'));
    final canvasId = tester.widget<CanvasScreen>(find.byType(CanvasScreen)).canvasIdHex!;
    expect(find.descendant(of: position, matching: find.text('Default')), findsOneWidget);
    await tester.tap(position);
    await _settle(tester);
    await tester.tap(find.text('Right').last);
    await _settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.right);
    expect((await store.load()).perCanvasPositions[canvasId], ToolPosition.right);
    await tester.tap(position);
    await _settle(tester);
    await tester.tap(find.text('Default').hitTestable().last);
    await _settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.bottom);
    expect((await store.load()).perCanvasPositions.containsKey(canvasId), isFalse);
    await tester.tap(position);
    await _settle(tester);
    await tester.tap(find.text('Top').last);
    await _settle(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.top);
    await tester.tap(find.text('Lock zoom'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.text('Lock pan'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.byTooltip('Close'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('inspector')));

    expect(find.text('View locked'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await _pumpUntilFound(tester, find.text('Zoom in'));
    expect(tester.widget<PopupMenuItem<GaugeAction>>(
      find.widgetWithText(PopupMenuItem<GaugeAction>, 'Zoom in'),
    ).enabled, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settle(tester);
    await tester.tap(find.text('Unlock'));
    await _pumpUntilGone(tester, find.byKey(const ValueKey('view-lock-pill')));

    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvas at $size');

      final dockRect = tester.getRect(find.byType(CanvasDock));
      final options = tester.getRect(find.byTooltip('More'));
      expect(dockRect.top, size.width < 820 ? options.bottom + 8 : options.top, reason: 'Top dock place at $size');
      expect(find.byTooltip('Pen').hitTestable(), findsOneWidget, reason: 'Pen at $size');
      final mmCardRect = tester.getRect(find.byKey(const ValueKey('minimap-card')));
      expect(mmCardRect.overlaps(dockRect), isFalse, reason: 'Overlap at $size');
      expect(mmCardRect.right <= size.width && mmCardRect.bottom <= size.height, isTrue);

      await tester.tap(find.byKey(const ValueKey('minimap-expand')));
      await _pumpUntilFound(tester, find.byKey(const ValueKey('minimap-expanded-card')));
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Expanded map at $size');
      await tester.tap(find.byKey(const ValueKey('minimap-collapse')));
      await _pumpUntilGone(tester, find.byKey(const ValueKey('minimap-expanded-card')));

      await tester.tap(find.byTooltip('More'));
      final inspector = find.byKey(const ValueKey('inspector'));
      await _pumpUntilFound(tester, inspector);
      await _settle(tester);
      final canvasPoint = Offset(size.width * 0.25, size.height * 0.2);
      expect(tester.getRect(inspector).contains(canvasPoint), isFalse);
      await tester.tapAt(canvasPoint,
          kind: size.width < 1000 ? PointerDeviceKind.touch : PointerDeviceKind.mouse);
      await _pumpUntilGone(tester, inspector);
      expect(inspector, findsNothing, reason: 'Outside press dismisses Settings at $size');
    }

    await tester.tap(find.byTooltip('More'));
    final minimapSetting = find.byKey(const ValueKey('Minimap'));
    await _pumpUntilFound(tester, minimapSetting);
    await tester.ensureVisible(minimapSetting);
    await tester.tap(minimapSetting);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.tap(find.text('Off').last);
    await tester.pump(const Duration(milliseconds: 250));
    await _settle(tester);
    await tester.tap(find.byTooltip('Close'));
    await _settle(tester);
    expect(find.byKey(const ValueKey('minimap-card')), findsNothing);
    expect((await store.load()).minimapVisible, isFalse);

    await tester.tap(find.byTooltip('More'));
    await _settle(tester);
    Future<void> choose(Finder dropdown, String value) async {
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await _settle(tester);
      await tester.tap(find.text(value).hitTestable().last);
      await _settle(tester);
    }

    await choose(find.byKey(const ValueKey('canvas-tool-position')), 'Right');
    await choose(minimapSetting, 'Top left');
    final gaugeSetting = find.byKey(const ValueKey('Zoom gauge'));
    expect(tester.widget<InstantDropdown<ZoomGaugePosition>>(gaugeSetting).value,
        ZoomGaugePosition.left);
    expect(tester.widget<InstantDropdown<ZoomGaugePosition>>(gaugeSetting).items
        .singleWhere((item) => item.value == ZoomGaugePosition.right).enabled, isFalse);
    await choose(gaugeSetting, 'Off');
    final hideSetting = find.text('Keep Back and Settings hidden');
    await tester.ensureVisible(hideSetting);
    await tester.tap(hideSetting);
    await _settle(tester);
    await tester.tap(find.byTooltip('Close'));
    await _settle(tester);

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
    final backCenter = tester.getCenter(back);
    final moreCenter = tester.getCenter(more);
    await _drawStroke(tester, const Offset(480, 320), const Offset(700, 320));
    await _settle(tester);
    expect(more, findsNothing);
    expect(back, findsNothing);
    await tester.tapAt(moreCenter);
    await _settle(tester);
    expect(more, findsOneWidget);
    expect(back, findsNothing);
    await tester.tapAt(backCenter);
    await _settle(tester);
    expect(back, findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
