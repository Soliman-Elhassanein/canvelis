import 'dart:math' as math;

import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/brush_cursor.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/floating_palette.dart';
import 'package:canvelis/screens/hold_to_straighten.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _phone = Size(375, 740);
const _tablet = Size(820, 1180);
const _desktop = Size(1440, 900);
const _settings = DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left,
    floatingPaletteVisible: false, minimapVisible: false, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

const _hold = HoldToStraighten.holdTime;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late DeviceSettings saved;
  late Size canvas;

  Future<void> on(TargetPlatform platform, Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = platform;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> open(WidgetTester tester, {Size size = _desktop, DeviceSettings settings = _settings, double uiScale = 1,
      bool inkLayer = false}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = settings;
    canvas = size / uiScale;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: AppScaleWrapper(scale: uiScale, child: StatefulBuilder(
      builder: (context, setState) => CanvasScreen(
        inkLayer: inkLayer,
        settings: saved,
        onUpdateSettings: (next) async {
          setState(() => saved = next);
          return next;
        },
      ),
    ))));
    await tester.pump();
  }

  Rect? ink() {
    core.invalidateTiles();
    final frame = core.frame(width: canvas.width, height: canvas.height, frameIntervalUs: BigInt.from(16_667));
    Rect? bounds;
    for (final tile in frame.tiles) {
      final (mesh, t) = (tile.changedMesh!, tile.transform);
      for (var i = 0; i < mesh.outlinePoints.length; i += 2) {
        final at = Offset(mesh.outlinePoints[i] * t.scale + t.translateX, mesh.outlinePoints[i + 1] * t.scale + t.translateY);
        bounds = bounds?.expandToInclude(at & Size.zero) ?? at & Size.zero;
      }
    }
    return bounds;
  }

  void expectInk(Rect line, {double slack = .1}) {
    final shown = ink()!;
    final wanted = line.inflate(1.5);
    for (final (a, b) in [(shown.left, wanted.left), (shown.top, wanted.top), (shown.right, wanted.right), (shown.bottom, wanted.bottom)]) {
      expect(a, closeTo(b, slack), reason: '$shown is not $wanted');
    }
  }

  Future<void> tool(WidgetTester tester, String name) async {
    await tester.tap(find.byTooltip(name));
    await tester.pump();
  }

  Future<TestGesture> press(WidgetTester tester, List<Offset> points, {PointerDeviceKind kind = PointerDeviceKind.mouse}) async {
    final gesture = await tester.startGesture(points.first, kind: kind);
    await tester.pump();
    for (final (i, p) in points.skip(1).indexed) {
      await gesture.moveTo(p, timeStamp: Duration(milliseconds: (i + 1) * 4));
      await tester.pump(const Duration(milliseconds: 4));
    }
    return gesture;
  }

  Future<void> lift(WidgetTester tester, TestGesture gesture) async {
    await gesture.up();
    await tester.pump();
  }

  List<Offset> roughBox(Rect box) {
    final corners = [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft, box.topLeft];
    return [
      for (var side = 0; side < 4; side++)
        for (var i = 0; i < 30; i++)
          Offset.lerp(corners[side], corners[side + 1], i / 30)! + Offset(2 * math.sin(i / 2), 2 * math.cos(i / 3)),
      box.topLeft + const Offset(1, 2),
    ];
  }

  Finder ring() => find.byType(StraightenedRing);

  core.Tool selected(WidgetTester tester) => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

  const start = Offset(500, 300);
  const stylus = PointerDeviceKind.stylus;
  const delay = Duration(milliseconds: 500);

  testWidgets('holding a stylus erases only after moving and restores each brush in one undo', (tester) async {
    for (final brush in [core.Tool.draw, core.Tool.highlight]) {
      await open(tester, settings: _settings.copyWith(eraserMode: EraserMode.stroke));
      for (final x in [500.0, 580.0]) {
        await lift(tester, await press(tester, [Offset(x, 260), Offset(x, 340)]));
      }
      final before = ink()!;
      if (brush == core.Tool.highlight) await tool(tester, 'Highlighter');
      final pen = await press(tester, [start, start + const Offset(4, 0)], kind: stylus);
      await tester.pump(delay);
      expect(selected(tester), core.Tool.eraseStroke);
      expect(ink(), before);
      await pen.moveTo(const Offset(620, 300));
      await tester.pump(delay);
      expect(ink(), isNull);
      expect(ring(), findsNothing);
      await lift(tester, pen);
      expect(selected(tester), brush);
      core.undo();
      expect(ink(), before);
      core.undo();
      core.undo();
      expect(core.canUndo(), isFalse);
      expect(ink(), isNull);
      await lift(tester, await press(tester, [start], kind: stylus));
      expect(ink(), isNotNull);
    }
  });

  testWidgets('dots, slow writing, other pointers and disabled holds keep writing', (tester) async {
    await open(tester);
    final dot = await press(tester, [start], kind: stylus);
    await tester.pump(const Duration(milliseconds: 300));
    await lift(tester, dot);
    expect(ink(), isNotNull);
    final slow = await press(tester, [start], kind: stylus);
    for (final x in [2, 4, 6, 7, 0]) {
      await slow.moveTo(start + Offset(x.toDouble(), 0));
      await tester.pump(const Duration(milliseconds: 90));
    }
    await tester.pump(delay);
    expect(selected(tester), core.Tool.draw);
    await lift(tester, slow);
    for (final kind in [stylus, PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.invertedStylus]) {
      await open(tester, settings: _settings.copyWith(holdToErase: kind != stylus));
      final point = await press(tester, [start], kind: kind);
      await tester.pump(delay);
      expect(selected(tester), core.Tool.draw);
      await lift(tester, point);
      if (kind == PointerDeviceKind.touch) await tester.pump(const Duration(seconds: 5));
      expect(ink(), isNotNull);
    }
  });

  testWidgets('the eraser cursor appears at 500 ms and interruptions end the temporary tool', (tester) async {
    await open(tester, settings: _settings.copyWith(palmRejection: false, fingerToPan: false));
    for (final end in ['cancel', 'second', 'away', 'change']) {
      final pen = await press(tester, [start, start + const Offset(6, 0)], kind: stylus);
      await tester.pump(const Duration(milliseconds: 495));
      expect(selected(tester), core.Tool.draw);
      await tester.pump(const Duration(milliseconds: 1));
      expect(selected(tester), core.Tool.erasePart);
      final cursor = tester.widget<BrushCursorOverlay>(find.byType(BrushCursorOverlay));
      expect(cursor.position.value, start + const Offset(6, 0));
      expect(cursor.diameter, eraserCursorDiameterPx);
      expect(find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(CustomPaint)), findsOneWidget);
      switch (end) {
        case 'second':
          final finger = await tester.startGesture(const Offset(700, 300), pointer: 77);
          await finger.cancel();
        case 'away':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case 'change':
          await tool(tester, 'Highlighter');
        case 'cancel':
          await pen.cancel();
      }
      await tester.pump();
      expect(selected(tester), end == 'change' ? core.Tool.highlight : core.Tool.draw);
      if (end != 'cancel') await lift(tester, pen);
      expect(core.canUndo(), isFalse, reason: end);
    }
  });

  testWidgets('a resting palm neither stops a hold nor ends the erasing', (tester) async {
    await open(tester, settings: _settings.copyWith(eraserMode: EraserMode.stroke));
    for (final palmFirst in [true, false]) {
      await lift(tester, await press(tester, const [Offset(580, 260), Offset(580, 340)], kind: stylus));
      Future<TestGesture> rest() => tester.startGesture(const Offset(700, 400), pointer: 77);
      final early = palmFirst ? await rest() : null;
      final pen = await press(tester, [start], kind: stylus);
      await tester.pump(const Duration(milliseconds: 250));
      final palm = early ?? await rest();
      await tester.pump(delay);
      expect(selected(tester), core.Tool.eraseStroke);
      expect(tester.widget<BrushCursorOverlay>(find.byType(BrushCursorOverlay)).position.value, start);
      await palm.moveBy(const Offset(3, 0));
      await pen.moveTo(const Offset(620, 300));
      await tester.pump();
      await palm.up();
      await tester.pump();
      expect(selected(tester), core.Tool.eraseStroke);
      await lift(tester, pen);
      expect(ink(), isNull);
      expect(selected(tester), core.Tool.draw);
    }
  });

  testWidgets('a stationary hold switches tools without native ink, marks or history', (tester) => on(TargetPlatform.android, () async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, (call) async {
      if (call.method == 'setEnabled' || call.method == 'clear') calls.add('${call.method} ${call.arguments}');
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, null));
    await open(tester, inkLayer: true);
    await tester.pump();
    final pen = await press(tester, [start], kind: stylus);
    await tester.pump(delay);
    expect(selected(tester), core.Tool.erasePart);
    await pen.moveTo(start);
    await lift(tester, pen);
    expect(selected(tester), core.Tool.draw);
    expect(calls, isEmpty);
    expect(core.canUndo(), isFalse);
    expect(ink(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('Shapes sits after the highlighter, opens its choice on a second press and remembers it', (tester) => on(TargetPlatform.linux, () async {
    final semantics = tester.ensureSemantics();
    for (final size in const [_phone, _tablet, _desktop]) {
      for (final position in ToolPosition.values) {
        await open(tester, size: size, settings: _settings.copyWith(defaultToolPosition: position));
        final dock = find.byType(CanvasDock);
        double along(String name) {
          final at = tester.getCenter(find.byTooltip(name)) - tester.getTopLeft(dock);
          return position == ToolPosition.left || position == ToolPosition.right ? at.dy : at.dx;
        }

        expect(along('Shapes'), greaterThan(along('Highlighter')), reason: '$size $position');
        expect(along('Shapes'), lessThan(along('Eraser')), reason: '$size $position');
        await tool(tester, 'Shapes');
        expect(find.byType(ShapePopover), findsNothing, reason: 'the first press only takes the tool');
        expect(tester.widget<CanvasDock>(dock).selectedTool, core.Tool.shape);
        await tool(tester, 'Shapes');
        final popover = tester.getRect(find.byType(ShapePopover));
        expect(popover.width, lessThan(300));
        expect(find.descendant(of: find.byType(ShapePopover), matching: find.byIcon(Icons.check)), findsNothing);
        expect((Offset.zero & size).intersect(popover), popover, reason: 'all of it shows at $size $position');
        expect(popover.overlaps(tester.getRect(dock)), isFalse, reason: '$size $position');
        for (final name in ['Line', 'Arrow', 'Rectangle', 'Ellipse']) {
          final option = tester.getRect(find.descendant(of: find.byType(ShapePopover), matching: find.bySemanticsLabel(name)));
          expect(popover.intersect(option), option, reason: '$name at $size $position');
          expect(option.shortestSide, 32, reason: '$name at $size $position');
        }
        expect(tester.takeException(), isNull, reason: '$size $position');
      }
    }
    await tester.tap(find.text('Dashed'));
    await tester.pump();
    expect(saved.shapeDashed, isTrue);
    expect(saved.penKind, PenKind.fountain);
    await tester.tap(find.bySemanticsLabel('Ellipse'));
    await tester.pump();
    expect(find.byType(ShapePopover), findsNothing);
    expect(saved.shapeKind, core.ShapeKind.ellipse);
    expect(find.bySemanticsLabel(RegExp(r'^Shapes, ellipse')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    semantics.dispose();
  }));

  for (final size in [_phone, _tablet, _desktop]) {
    testWidgets('chosen pen and shape samples use the selected fill at ${size.width}', (tester) => on(TargetPlatform.linux, () async {
      await open(tester, size: size);
      void check(String label) {
        final button = find.ancestor(of: find.text(label), matching: find.byType(OutlinedButton));
        final fill = tester.widget<OutlinedButton>(button).style!.backgroundColor?.resolve({});
        expect(fill, BrandTokens.of(tester.element(button)).selected);
      }
      await tool(tester, 'Pen');
      check('Fountain');
      await tester.tap(find.text('Dashed'));
      await tester.pump();
      check('Dashed');
      await tool(tester, 'Shapes');
      await tool(tester, 'Shapes');
      check('Solid');
      await tester.tap(find.text('Dashed'));
      await tester.pump();
      check('Dashed');
      await tester.pumpWidget(const SizedBox.shrink());
    }));
  }

  testWidgets('U takes the Shapes tool', (tester) => on(TargetPlatform.linux, () async {
    await open(tester);
    core.Tool chosen() => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;
    expect(chosen(), core.Tool.draw);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
    await tester.pump();
    expect(chosen(), core.Tool.shape);
  }));

  testWidgets('pen, touch and mouse drag each shape out where they press, at every size of the controls', (tester) => on(TargetPlatform.linux, () async {
    for (final uiScale in const [1.0, .75]) {
      for (final kind in const [PointerDeviceKind.mouse, PointerDeviceKind.stylus, PointerDeviceKind.touch]) {
        for (final shape in core.ShapeKind.values) {
          await open(tester, uiScale: uiScale, settings: _settings.copyWith(shapeKind: shape));
          await tool(tester, 'Shapes');
          await lift(tester, await press(tester, const [Offset(400, 300), Offset(500, 380), Offset(600, 440)], kind: kind));
          final line = Rect.fromPoints(const Offset(400, 300) / uiScale, const Offset(600, 440) / uiScale);
          final sides = shape == core.ShapeKind.line ? null : line;
          final shown = ink()!;
          expect(shown.center.dx, closeTo(line.center.dx, 1), reason: '$shape by $kind at $uiScale');
          expect(shown.center.dy, closeTo(line.center.dy, 1), reason: '$shape by $kind at $uiScale');
          if (sides != null) expectInk(sides, slack: 1);
          core.undo();
          expect(core.canUndo(), isFalse, reason: 'one shape, one step');
        }
      }
    }
  }));

  testWidgets('a press, Escape, a second finger and a lost pointer leave no shape', (tester) => on(TargetPlatform.linux, () async {
    await open(tester);
    await tool(tester, 'Shapes');
    await lift(tester, await press(tester, const [Offset(500, 300)]));
    expect(core.canUndo(), isFalse, reason: 'a press');

    var drag = await press(tester, const [Offset(500, 300), Offset(700, 500)]);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await drag.moveTo(const Offset(800, 600));
    await lift(tester, drag);
    expect(core.canUndo(), isFalse, reason: 'Escape');

    drag = await press(tester, const [Offset(500, 300), Offset(700, 500)], kind: PointerDeviceKind.stylus);
    await drag.cancel();
    await tester.pump();
    expect(core.canUndo(), isFalse, reason: 'a lost pointer');

    await open(tester);
    await tool(tester, 'Shapes');
    drag = await press(tester, const [Offset(500, 300), Offset(700, 500)], kind: PointerDeviceKind.touch);
    final second = await tester.startGesture(const Offset(900, 300), pointer: 77);
    await tester.pump();
    await drag.moveTo(const Offset(720, 520));
    await lift(tester, drag);
    await lift(tester, second);
    expect(core.canUndo(), isFalse, reason: 'a second finger');

    await lift(tester, await press(tester, const [Offset(500, 300), Offset(700, 500)]));
    expect(core.canUndo(), isTrue, reason: 'the next one is drawn again');
  }));

  testWidgets('Shift makes the sides equal while it is held, even without a move', (tester) => on(TargetPlatform.linux, () async {
    await open(tester);
    await tool(tester, 'Shapes');
    final drag = await press(tester, const [Offset(500, 300), Offset(700, 400)]);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await lift(tester, drag);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expectInk(const Rect.fromLTRB(500, 300, 700, 500));
  }));

  testWidgets('the shape takes the color and size of the pen, which the palette changes', (tester) => on(TargetPlatform.linux, () async {
    await open(tester, settings: _settings.copyWith(floatingPaletteVisible: true, penColor: 0xFFD93025));
    await tool(tester, 'Shapes');
    final palette = tester.widget<FloatingPalette>(find.byType(FloatingPalette));
    expect((palette.visible, palette.color, palette.width), (true, 0xFFD93025, 3.0));
    palette.onChanged(0xFF1F7A3D, 8);
    await tester.pump();
    await lift(tester, await press(tester, const [Offset(500, 300), Offset(700, 400)]));
    core.invalidateTiles();
    final frame = core.frame(width: canvas.width, height: canvas.height, frameIntervalUs: BigInt.from(16_667));
    expect(frame.tiles.single.changedStyles!.single.color, 0xFF1F7A3D);
    expect(ink()!.height, closeTo(108, .1));
  }));

  testWidgets('holding the pen still at the end straightens a stroke and undo goes back in two steps', (tester) => on(TargetPlatform.linux, () async {
    const box = Rect.fromLTRB(500, 300, 760, 480);
    for (final kind in const [PointerDeviceKind.stylus, PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      await open(tester, settings: _settings.copyWith(palmRejection: false, fingerToPan: false));
      await lift(tester, await press(tester, roughBox(box), kind: kind));
      final rough = ink();

      await open(tester, settings: _settings.copyWith(palmRejection: false, fingerToPan: false));
      final pen = await press(tester, roughBox(box), kind: kind);
      for (var i = 0; i < 40; i++) {
        await pen.moveTo(box.topLeft + Offset(1 + 1.5 * math.sin(i * 1.0), 2 + 1.5 * math.cos(i * 1.7)),
            timeStamp: Duration(milliseconds: 1000 + i * 11));
        await tester.pump(const Duration(milliseconds: 11));
      }
      expect(ring(), findsNothing, reason: 'not before ${_hold.inMilliseconds} ms');
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 60));
      expect(ring(), findsOneWidget, reason: 'a trembling hand is still, $kind');
      expect(tester.getCenter(ring()), within(distance: 9, from: box.topLeft));
      await pen.moveTo(const Offset(900, 700));
      await lift(tester, pen);
      expectInk(box, slack: 3);
      core.undo();
      expect(ink(), rough);
      core.undo();
      expect(core.canUndo(), isFalse);
    }
  }));

  testWidgets('only a hold at the end of a moved pen stroke straightens, and the switch turns it off', (tester) => on(TargetPlatform.linux, () async {
    const box = Rect.fromLTRB(500, 300, 760, 480);
    Future<void> held(TestGesture pen) async {
      await tester.pump(_hold * 2);
      await tester.pump();
      expect(ring(), findsNothing);
      await lift(tester, pen);
      core.undo();
      expect(core.canUndo(), isFalse, reason: 'one step only');
    }

    await open(tester);
    await held(await press(tester, [box.topLeft, box.topLeft + const Offset(2, 1)]));
    await held(await press(tester, const [Offset(500, 300), Offset(560, 420), Offset(620, 300), Offset(680, 420), Offset(740, 300)]));

    final early = await press(tester, [box.topLeft]);
    await tester.pump(_hold * 2);
    for (final p in roughBox(box)) {
      await early.moveTo(p);
      await tester.pump(const Duration(milliseconds: 4));
    }
    await lift(tester, early);
    await tester.pump(_hold * 2);
    expect(ring(), findsNothing, reason: 'a hold before drawing or after lifting is not this one');
    core.undo();

    await tool(tester, 'Highlighter');
    await held(await press(tester, roughBox(box)));

    await open(tester, settings: _settings.copyWith(holdToStraighten: false));
    await held(await press(tester, roughBox(box)));
  }));

  testWidgets('a pen held still before it has moved is never a hold to straighten', (tester) async {
    final held = <Offset>[];
    final hold = HoldToStraighten(held.add);
    hold.down(Offset.zero);
    await tester.pump(_hold * 2);
    hold.move(const Offset(4, 4));
    await tester.pump(_hold * 2);
    expect(held, isEmpty);
    hold.move(const Offset(40, 0));
    await tester.pump(_hold);
    expect(held, const [Offset(40, 0)]);
  });

  testWidgets('the ring is not shown when motion is turned off', (tester) async {
    for (final still in [false, true]) {
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData(disableAnimations: still),
        child: Directionality(textDirection: TextDirection.ltr, child: Stack(children: [StraightenedRing(key: UniqueKey(), at: const Offset(50, 50))])),
      ));
      await tester.pump(const Duration(milliseconds: 105));
      expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, still ? 0 : closeTo(1, .01));
      await tester.pumpAndSettle();
      expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 0);
    }
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final kind in PenKind.values) {
      testWidgets('${platform.name} skips native preview setup and geometry for ${kind.name}', (tester) => on(platform, () async {
        final calls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, (call) async {
          calls.add(call.method);
          return null;
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, null));
        await open(tester, inkLayer: true, settings: _settings.copyWith(penKind: kind, compact: true));
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        expect(calls, platform == TargetPlatform.android ? ['setCanvasTop'] : isEmpty);
      }));
    }
  }

  for (final kind in PenKind.values) {
    testWidgets('native pressure ink stays off for ${kind.name}', (tester) => on(TargetPlatform.android, () async {
      final enabled = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, (call) async {
        if (call.method == 'setEnabled') enabled.add(call.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, null));
      await open(tester, inkLayer: true, settings: _settings.copyWith(penKind: kind));
      await tester.pump();
      final pen = await press(tester, roughBox(const Rect.fromLTRB(500, 300, 760, 480)), kind: PointerDeviceKind.stylus);
      await tester.pump(_hold);
      await tester.pump();
      expect(ring(), findsOneWidget);
      await lift(tester, pen);
      await (await press(tester, const [Offset(500, 600), Offset(700, 640)], kind: PointerDeviceKind.stylus)).cancel();
      await tester.pump();
      expect(enabled, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    }));
  }
}
