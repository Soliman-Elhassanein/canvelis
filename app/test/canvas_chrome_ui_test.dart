import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/ink_ring.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late DeviceSettings saved;

  Future<void> open(WidgetTester tester, Size size, DeviceSettings settings) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = settings;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: settings,
        onUpdateSettings: (next) async => saved = next,
      ),
    ));
    await tester.pump();
  }

  const quietHints = {'inkRing', 'pinchExit'};
  double dockOpacity(WidgetTester tester) => tester
      .widgetList<AnimatedOpacity>(find.ancestor(of: find.byType(CanvasDock), matching: find.byType(AnimatedOpacity)))
      .first
      .opacity;
  const desktop = Size(1440, 900);
  const phone = Size(375, 740);

  testWidgets('the bottom dock puts Hand after Select at phone, tablet and desktop sizes', (tester) async {
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
      final order = ['Pen', 'Highlighter', 'Eraser', 'Select', 'Hand', 'Undo', 'Redo'];
      final xs = [for (final name in order) tester.getCenter(find.byTooltip(name)).dx];
      for (var i = 1; i < xs.length; i++) {
        expect(xs[i], greaterThan(xs[i - 1]), reason: '${order[i]} after ${order[i - 1]} at $size');
      }
      final dock = tester.getRect(find.byType(CanvasDock));
      expect(dock.bottom, greaterThan(size.height - 80), reason: 'bottom dock at $size');
      for (final name in order) {
        final r = tester.getRect(find.byTooltip(name));
        expect(r.width >= 48 && r.height >= 48, isTrue, reason: '$name target at $size is $r');
        expect(dock.contains(r.center), isTrue, reason: '$name is visible at $size');
      }
    }
  });

  testWidgets('Hand stays reachable with saved left, right and top positions on a phone', (tester) async {
    for (final (position, test) in <(ToolPosition, bool Function(Rect))>[
      (ToolPosition.left, (r) => r.center.dx < 200),
      (ToolPosition.right, (r) => r.center.dx > phone.width - 200),
      (ToolPosition.top, (r) => r.center.dy < 200),
    ]) {
      await open(tester, phone,
        DeviceSettings(penPopupShown: true, defaultToolPosition: position, seenHints: quietHints));
      expect(test(tester.getRect(find.byType(CanvasDock))), isTrue, reason: '$position');
      await tester.tap(find.byTooltip('Hand').hitTestable());
      await tester.pump();
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
    }
  });

  testWidgets('top dock sits one gutter below the canvas controls', (tester) async {
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, const DeviceSettings(
        penPopupShown: true,
        defaultToolPosition: ToolPosition.top,
        seenHints: quietHints,
      ));

      final header = tester.getRect(find.byType(CanvasTopBar));
      final dock = tester.getRect(find.byType(CanvasDock));
      expect(dock.top - header.bottom, 8, reason: '$size');
      expect(find.byTooltip('Pen').hitTestable(), findsOneWidget, reason: '$size');

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final position = find.byKey(const ValueKey('canvas-tool-position'));
      expect(find.descendant(of: position, matching: find.text('Default')), findsOneWidget);
      await tester.ensureVisible(position);

      Future<void> choosePosition(String label) async {
        await tester.tap(position);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text(label).hitTestable().last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      await choosePosition('Bottom');
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.bottom);
      await choosePosition('Default');
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.top);
    }
  });

  Color? circle(WidgetTester tester, String key) {
    final box = tester
        .widget<AnimatedContainer>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(AnimatedContainer)))
        .decoration! as BoxDecoration;
    return box.color!.a == 0 ? null : box.color;
  }

  testWidgets('switching tools finishes queued ink and releases the active Hand drag', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final pen = await tester.startGesture(const Offset(600, 430), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(70, 0));
    await tester.tap(find.byTooltip('Hand'));
    await tester.pump();
    expect(core.canUndo(), isTrue);
    expect(circle(tester, 'dock-tip-draw'), isNull);
    expect(circle(tester, 'dock-tip-hand'), isNotNull);
    await pen.up();
    await tester.pump();

    core.undo();
    final hand = await tester.startGesture(const Offset(600, 430), kind: PointerDeviceKind.stylus);
    await hand.moveBy(const Offset(70, 0));
    await tester.pump(const Duration(milliseconds: 550));
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing);
    expect(dockOpacity(tester), 1);
    expect(core.canUndo(), isFalse);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    final camera = core.navigationRevision();
    await hand.moveBy(const Offset(70, 0));
    await hand.up();
    await tester.pump();
    expect(core.navigationRevision(), camera);
    expect(core.canUndo(), isFalse);
    expect(circle(tester, 'dock-tip-hand'), isNull);
  });

  testWidgets('only the tool in use sits on a circle, and the pen circle shows the current pen color', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    expect(circle(tester, 'dock-tip-draw'), Color(DrawingPresets.darkInk));
    for (final other in ['dock-tip-highlight', 'dock-tip-erase', 'dock-tip-select', 'dock-tip-hand']) {
      expect(circle(tester, other), isNull, reason: '$other is not in use');
    }
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('Blue'));
    await tester.pump();
    expect(circle(tester, 'dock-tip-draw'), const Color(0xFF1E64E8));

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(circle(tester, 'dock-tip-draw'), isNull, reason: 'the pen circle goes when the pen is not in use');
    expect(circle(tester, 'dock-tip-highlight'), Color(DrawingPresets.yellow));
  });

  testWidgets('one Eraser holds both modes; tapping it again picks one and it is remembered', (tester) async {
    final semantics = tester.ensureSemantics();
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    expect(find.byTooltip('Erase part'), findsNothing);
    expect(find.byTooltip('Erase stroke'), findsNothing);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.byType(EraserModePopover), findsNothing, reason: 'the first tap only picks the eraser');
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase part')), findsOneWidget);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.byType(EraserModePopover), findsOneWidget);
    final whole = find.bySemanticsLabel('Erase whole stroke');
    expect(tester.getSize(whole).height, greaterThanOrEqualTo(48));
    await tester.tap(whole);
    await tester.pump();
    expect(find.byType(EraserModePopover), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase whole stroke')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.eraserMode, EraserMode.stroke);

    await tester.pumpWidget(const SizedBox.shrink());
    await open(tester, desktop, saved);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase whole stroke')), findsOneWidget,
      reason: 'the chosen mode survives a restart');
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('holding the active pen tip for 400 ms opens the ink ring; a pick applies and closes it', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-draw'))));
    await tester.pump(const Duration(milliseconds: 390));
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing);
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byKey(const ValueKey('ink-ring')), findsOneWidget);
    await gesture.up();
    await tester.pump();
    expect(find.byKey(const ValueKey('ink-ring')), findsOneWidget, reason: 'lifting the finger keeps it open');
    await tester.tap(find.byKey(const ValueKey('ink-ring-color-Red')));
    await tester.pump();
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penColor, 0xFFD93025);

    final again = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-draw'))));
    await tester.pump(const Duration(milliseconds: 450));
    await again.up();
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ink-ring-size-3')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penWidth, DrawingPresets.pen.sizes[3]);

    final third = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-draw'))));
    await tester.pump(const Duration(milliseconds: 450));
    await third.up();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing, reason: 'Esc closes with no change');
  });

  testWidgets('a still stylus opens the ring after 500 ms; a moving one draws; lifting on a color picks it', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final moving = await tester.startGesture(const Offset(700, 400), kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 100));
    await moving.moveBy(const Offset(9, 0));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing, reason: 'moved 9 px: a stroke, not a hold');
    await moving.up();
    await tester.pump();

    final still = await tester.startGesture(const Offset(700, 450), kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 100));
    await still.moveBy(const Offset(6, 0));
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.byKey(const ValueKey('ink-ring')), findsOneWidget);
    final green = tester.getCenter(find.byKey(const ValueKey('ink-ring-color-Green')));
    await still.moveTo(green);
    await tester.pump();
    await still.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const ValueKey('ink-ring')), findsNothing);
    expect(saved.penColor, 0xFF188038);
    expect(dockOpacity(tester), 1, reason: 'the controls come back after a pick from a stylus hold');
  });

  testWidgets('quiet mode fades the dock 150 ms into a stroke and brings it back when the pen lifts', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final pen = await tester.startGesture(const Offset(700, 400), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 16));
    await pen.moveBy(const Offset(20, 0));
    await tester.pump(const Duration(milliseconds: 120));
    expect(dockOpacity(tester), 1, reason: 'still shown before 150 ms');
    await pen.moveBy(const Offset(20, 0));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump();
    expect(dockOpacity(tester), 0, reason: 'quiet after 150 ms');
    await pen.up();
    await tester.pump();
    await tester.pump();
    expect(dockOpacity(tester), 1, reason: 'back as soon as the pen lifts');
  });

  testWidgets('the ink ring hint shows once and stays dismissed', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true));
    expect(find.text(InkRingHint.text), findsOneWidget);
    await tester.tap(find.byTooltip('Dismiss hint'));
    await tester.pump();
    expect(find.text(InkRingHint.text), findsNothing);
    expect(saved.seenHints, contains('inkRing'));
    await open(tester, desktop, saved);
    expect(find.text(InkRingHint.text), findsNothing);
  });

  test('the ring finds its items and moves inward to stay whole', () {
    const presets = DrawingPresets.pen;
    final fitted = InkRing.fit(const Offset(10, 10), const Size(400, 400));
    expect(fitted.dx - InkRing.radius, greaterThanOrEqualTo(0));
    expect(fitted.dy - InkRing.radius, greaterThanOrEqualTo(0));
    const c = Offset(200, 200);
    expect(InkRing.itemAt(c + const Offset(0, -74), c, presets), InkRingItem.color(presets.colors.first.$2));
    expect(InkRing.itemAt(c + const Offset(-45, 0), c, presets), InkRingItem.size(presets.sizes.first));
    expect(InkRing.itemAt(c + const Offset(0, 40), c, presets), isNull);
  });
}
