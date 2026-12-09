// Walks the redesigned app at four sizes in light and dark and fails on any Flutter error or
// overflow. With --dart-define=SHOT_DIR=<folder> it also saves a screenshot of each step.
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _shotDir = String.fromEnvironment('SHOT_DIR');

Future<void> _settle(WidgetTester tester, [int frames = 8]) async {
  for (var i = 0; i < frames; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Future<void> _until(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 200 && finder.evaluate().isEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump(const Duration(milliseconds: 25));
  }
  expect(finder, findsWidgets);
}

Future<void> _shot(WidgetTester tester, String name) async {
  await _settle(tester);
  expect(tester.takeException(), isNull, reason: name);
  if (_shotDir.isEmpty) return;
  final view = tester.binding.renderViews.first;
  final layer = view.debugLayer! as OffsetLayer;
  await tester.runAsync(() async {
    final image = await layer.toImage(Offset.zero & view.size, pixelRatio: 1);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$_shotDir/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

Future<void> _scribble(WidgetTester tester, Offset center, double r, double phase) async {
  final g = await tester.startGesture(center + Offset(r * math.cos(phase), 0), kind: PointerDeviceKind.mouse);
  for (var i = 1; i <= 40; i++) {
    final t = i / 40;
    await g.moveTo(center + Offset(r * math.cos(phase + t * 6), r * 0.5 * math.sin(phase + t * 9) + t * 30));
    await tester.pump(const Duration(milliseconds: 8));
  }
  await g.up();
  await _settle(tester, 2);
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder.first);
  await _settle(tester);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  for (final theme in [ThemeChoice.light, ThemeChoice.dark]) {
    for (final size in const [Size(375, 740), Size(820, 1180), Size(1180, 820), Size(1440, 900)]) {
      final tag = '${theme.name}_${size.width.toInt()}x${size.height.toInt()}';
      testWidgets('walkthrough $tag', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        final root = await Directory.systemTemp.createTemp('canvelis-walk-');
        final folder = Directory('${root.path}/Canvases')..createSync();
        Directory('${folder.path}/Physics').createSync();
        final store = SettingsStore(directory: '${root.path}/settings');
        core.loadScene(seed: BigInt.zero, strokes: 0);

        CanvelisApp app(DeviceSettings settings) => CanvelisApp(
          key: UniqueKey(),
          initialSettings: settings,
          settingsStore: store,
          previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
          trashStore: TrashStore(),
          journalDirectory: '${root.path}/journal',
          inkLayer: false,
        );

        // 1. First run.
        await tester.pumpWidget(app(DeviceSettings(themeChoice: theme)));
        await tester.pump(const Duration(milliseconds: 2600));
        await _shot(tester, '${tag}_01_first_run');

        // 2. The Desk, empty.
        final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true, themeChoice: theme);
        await store.save(settings);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(app(settings));
        await _until(tester, find.byTooltip('New canvas'));
        await _shot(tester, '${tag}_02_desk_empty');

        // 3. A canvas: dock, gauge, ink, quiet mode, ink ring hint.
        await _tap(tester, find.byTooltip('New canvas'));
        await _until(tester, find.byType(CanvasDock));
        await _settle(tester, 10);
        await _shot(tester, '${tag}_03_canvas_hint');
        if (find.byTooltip('Dismiss hint').evaluate().isNotEmpty) await _tap(tester, find.byTooltip('Dismiss hint'));
        final c = Offset(size.width / 2, size.height / 2);
        for (var i = 0; i < 4; i++) {
          await _scribble(tester, c + Offset(-60.0 + i * 30, -80.0 + i * 40), 70, i * 1.3);
        }
        await _shot(tester, '${tag}_04_canvas_ink');

        // 4. The ink ring from a dock hold.
        final pen = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-draw'))));
        await tester.pump(const Duration(milliseconds: 450));
        await pen.up();
        await _until(tester, find.byKey(const ValueKey('ink-ring')));
        await _shot(tester, '${tag}_05_ink_ring');
        await _tap(tester, find.byKey(const ValueKey('ink-ring-color-Blue')));

        // 5. The inspector.
        await _tap(tester, find.byKey(const ValueKey('inspector-button')));
        await _until(tester, find.byKey(const ValueKey('inspector')));
        await _shot(tester, '${tag}_06_inspector_view');
        await _tap(tester, find.byKey(const ValueKey('inspector-section-paper')));
        await _tap(tester, find.byKey(const ValueKey('paper-card-dotted')));
        await _shot(tester, '${tag}_07_inspector_paper');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settle(tester);

        // 6. The command bar.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _until(tester, find.byKey(const ValueKey('command-bar')));
        await tester.enterText(find.byType(TextField).last, 'fit');
        await _shot(tester, '${tag}_08_command_bar');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settle(tester);

        // 7. Deep zoom on the gauge.
        for (var i = 0; i < 4; i++) {
          core.zoomAt(x: c.dx, y: c.dy, factor: 2);
        }
        await _settle(tester);
        expect(find.byType(DepthGauge), findsOneWidget);
        await _shot(tester, '${tag}_09_gauge');

        // 8. Back to the Desk, then setup and a Pages canvas.
        await _tap(tester, find.byTooltip('Back'));
        await _until(tester, find.byKey(const ValueKey('new-canvas-setup-button')));
        await _settle(tester, 12);
        await _shot(tester, '${tag}_10_desk');
        await _tap(tester, find.byKey(const ValueKey('new-canvas-setup-button')));
        await _until(tester, find.byKey(const ValueKey('setup-title-field')));
        await _shot(tester, '${tag}_11_setup');
        await _tap(tester, find.byKey(const ValueKey('setup-create-button')));
        await _until(tester, find.byKey(const ValueKey('page-indicator-pill')));
        await _settle(tester, 10);
        await _shot(tester, '${tag}_12_pages_canvas');
        await _tap(tester, find.byKey(const ValueKey('inspector-button')));
        await _tap(tester, find.byKey(const ValueKey('inspector-section-pages')));
        await _shot(tester, '${tag}_13_inspector_pages');

        await tester.pumpWidget(const SizedBox.shrink());
        await root.delete(recursive: true);
      });
    }
  }
}
