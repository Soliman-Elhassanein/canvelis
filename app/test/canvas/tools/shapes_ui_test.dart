import 'dart:async' show Timer;
import 'dart:math' as math;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show CanvasPainter;
import 'package:canvelis/canvas_prefs.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart' show RunRecords;
import 'package:canvelis/screens/brush_cursor.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/compact_switch.dart';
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
      bool inkLayer = false, RunRecords? records}) async {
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
        records: records,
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
    for (final (brush, once) in [(core.Tool.draw, false), (core.Tool.highlight, false), (core.Tool.highlight, true)]) {
      await open(tester, settings: _settings.copyWith(eraserMode: EraserMode.stroke, eraserOnce: once));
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

  for (final (initial, wait, highlighter, cancel) in [
    (16, 17, false, false),
    (16, 550, false, false),
    (550, 17, false, false),
    (16, 550, true, true),
  ]) {
    testWidgets('stylus clock records each sample once delays=$initial/$wait cancel=$cancel', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records);
      await lift(tester, await press(tester, const [Offset(540, 260), Offset(540, 340)]));
      final seed = ink()!;
      if (highlighter) await tool(tester, 'Highlighter');
      final brush = selected(tester);
      final first = records.lines.length;
      final pen = await tester.createGesture(kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump(Duration(milliseconds: initial));
      await pen.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
      await tester.pump();
      await tester.pump(Duration(milliseconds: wait));
      await pen.moveTo(start + const Offset(80, 0), timeStamp: const Duration(milliseconds: 1033));
      await tester.pump(const Duration(milliseconds: 17));
      if (cancel) {
        await pen.cancel(timeStamp: const Duration(milliseconds: 1050));
      } else {
        await pen.up(timeStamp: const Duration(milliseconds: 1050));
      }
      await tester.pump();
      final rows = records.lines.skip(first).where((row) => row['kind'] == 'input').toList();
      expect(rows.map((row) => (row['phase'], row['os_event_us'])), [
        ('down', 1000000), ('move', 1016000), ('move', 1033000), (cancel ? 'cancel' : 'up', 1050000),
      ]);
      expect(rows.map((row) => row['input_id']).toSet(), hasLength(4));
      expect(rows.map((row) => row['frame_id']).whereType<int>().toSet(), hasLength(4));
      expect(rows.map((row) => row['gesture']), everyElement('draw'));
      expect(selected(tester), brush);
      final drawn = ink()!;
      expect(drawn.left, lessThanOrEqualTo(start.dx));
      expect(drawn.right, greaterThanOrEqualTo(start.dx + 80));
      expect(core.debugSessionStats().strokeCount, BigInt.two);
      core.undo();
      expect(ink(), seed);
      core.redo();
      expect(ink(), drawn);
      core.undo();
      core.undo();
      expect(core.canUndo(), isFalse);
      expect(ink(), isNull);
    });
  }

  for (final (down, drift, rest, move) in [
    (1000, 1016, 1033, 1500),
    (1000, 1100, 1050, 1060),
    (0, 0, 0, 0),
    (1000, 1016, 0, 1033),
  ]) {
    testWidgets('stylus clock keeps a true or unclocked hold at $move ms', (tester) async {
      await open(tester);
      final pen = await tester.createGesture(kind: stylus);
      await pen.down(start, timeStamp: Duration(milliseconds: down));
      await tester.pump();
      await pen.moveTo(start + const Offset(2, 0), timeStamp: Duration(milliseconds: drift));
      await tester.pump();
      await pen.moveTo(start + const Offset(4, 0), timeStamp: Duration(milliseconds: rest));
      await tester.pump();
      await tester.pump(delay);
      expect(selected(tester), core.Tool.erasePart);
      await pen.moveTo(start + const Offset(80, 0), timeStamp: Duration(milliseconds: move));
      await tester.pump();
      expect(selected(tester), core.Tool.erasePart);
      await pen.cancel(timeStamp: Duration(milliseconds: move));
      await tester.pump();
      expect(selected(tester), core.Tool.draw);
      expect(core.canUndo(), isFalse);
      expect(ink(), isNull);
    });
  }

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

  testWidgets('stylus clock hides provisional ink and resumes on queued motion', (tester) async {
    await open(tester);
    core.FrameOut visible() => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single.presentedFrame!;
    final pen = await tester.createGesture(kind: stylus);
    await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
    await pen.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
    await tester.pump();
    expect(visible().activeTransform, isNotNull);
    await tester.pump(delay);
    expect(selected(tester), core.Tool.erasePart);
    expect(visible().activeTransform, isNull);
    expect(visible().activeTip, isNull);
    await pen.moveTo(start + const Offset(80, 0), timeStamp: const Duration(milliseconds: 1033));
    await tester.pump();
    expect(visible().activeTransform, isNotNull);
    await pen.up(timeStamp: const Duration(milliseconds: 1050));
    await tester.pump();
    expect(ink()!.left, lessThanOrEqualTo(start.dx));
    core.undo();
    expect(ink(), isNull);
  });

  for (final touch in [false, true]) {
    testWidgets('stylus clock stalled handoff erases and undoes after ${touch ? 'touch preemption' : 'queued mouse lift'}', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records, settings: _settings.copyWith(
          eraserMode: EraserMode.stroke, palmRejection: true, fingerToPan: false));
      const top = Offset(540, 260), bottom = Offset(540, 340);
      if (touch) await lift(tester, await press(tester, const [top, bottom]));
      final first = records.lines.length;
      final previous = await tester.startGesture(touch ? const Offset(700, 400) : top,
          pointer: 77, kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse);
      await tester.pump();
      if (!touch) {
        await previous.moveTo(bottom);
        await tester.pump();
      }
      final down = records.lines.skip(first).firstWhere((row) => row['kind'] == 'input');
      expect((down['pointer'], down['gesture']), (77, 'draw'));
      expect(down['frame_id'], isA<int>());
      final handoff = records.lines.length;
      if (!touch) await previous.up();
      final pen = await tester.createGesture(pointer: 42, kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump(delay);
      final batch = records.lines.skip(handoff).where((row) => row['kind'] == 'input').toList();
      expect(batch.map((row) => (row['pointer'], row['phase'])), [if (!touch) (77, 'up'), (42, 'down')]);
      expect(batch.map((row) => row['frame_id']).toSet(), hasLength(1));
      expect(batch.last['frame_id'], isA<int>());
      expect(batch.last['frame_id'], isNot(down['frame_id']));
      expect(batch.last['gesture'], 'draw');
      expect(selected(tester), core.Tool.eraseStroke);
      final seed = ink()!;
      expect(seed.contains(const Offset(540, 300)), isTrue);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.ancestor(of: find.byType(CanvasDock), matching: find.byWidgetPredicate(
          (widget) => widget is IgnorePointer && widget.ignoring)), findsNothing);
      await pen.moveTo(const Offset(580, 300), timeStamp: const Duration(milliseconds: 1660));
      await tester.pump();
      expect(ink(), isNull);
      await pen.up(timeStamp: const Duration(milliseconds: 1676));
      if (touch) await previous.up(timeStamp: const Duration(milliseconds: 1680));
      await tester.pump();
      expect(selected(tester), core.Tool.draw);
      expect(ink(), isNull);
      core.undo();
      expect(ink(), seed);
      core.undo();
      expect(ink(), isNull);
      expect(core.canUndo(), isFalse);
    });
  }

  for (final cancel in [false, true]) {
    testWidgets('stylus clock queued mouse release prevents late straightening cancel=$cancel', (tester) async {
      await open(tester);
      final mouse = await press(tester, const [Offset(540, 260), Offset(540, 340)]);
      if (cancel) {
        await mouse.cancel();
      } else {
        await mouse.up();
      }
      await tester.pump(delay);
      expect(ring(), findsNothing);
      expect(ink()!.contains(const Offset(540, 300)), isTrue);
      expect(core.debugSessionStats().undoLen, BigInt.one);
      core.undo();
      expect(ink(), isNull);
      expect(core.canUndo(), isFalse);
    });
  }

  testWidgets('stylus clock stalled first cutoff keeps the earlier mouse visible', (tester) async {
    final records = RunRecords(recordFrameMemory: false);
    await open(tester, records: records);
    final mouse = await tester.startGesture(start, pointer: 77, kind: PointerDeviceKind.mouse);
    await mouse.moveTo(const Offset(570, 300));
    final pen = await tester.startGesture(const Offset(740, 350), pointer: 42, kind: stylus);
    await tester.pump(delay);
    final rows = records.lines.where((row) => row['kind'] == 'input').toList();
    expect(rows.map((row) => row['gesture']), ['draw', 'draw', 'ignored']);
    expect(rows.map((row) => row['frame_id']).toSet(), hasLength(1));
    expect(rows.first['frame_id'], isA<int>());
    expect(selected(tester), core.Tool.draw);
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single;
    expect(painter.presentedFrame!.activeTransform, isNotNull);
    await pen.cancel();
    await mouse.moveTo(const Offset(600, 300));
    await mouse.up();
    await tester.pump();
    expect(ink()!.right, greaterThanOrEqualTo(600));
    core.undo();
    expect(ink(), isNull);
  });

  testWidgets('stylus clock a second pen cannot claim an existing stroke', (tester) async {
    await open(tester);
    final owner = await tester.startGesture(start, pointer: 77, kind: PointerDeviceKind.mouse);
    await tester.pump();
    final other = await tester.startGesture(const Offset(740, 350), pointer: 42, kind: stylus);
    await tester.pump(delay);
    expect(selected(tester), core.Tool.draw);
    await other.cancel();
    await owner.moveTo(start + const Offset(100, 0));
    await owner.up();
    await tester.pump();
    expect(ink()!.right, greaterThanOrEqualTo(600));
    core.undo();
    expect(ink(), isNull);
  });

  Future<void> interruptBeforeCutoff(WidgetTester tester) async {
    Timer(const Duration(milliseconds: 510), () {
      tester.binding.handlePointerEvent(const PointerMoveEvent(
        pointer: 42, device: 1, kind: stylus, position: Offset(580, 300), delta: Offset(80, 0),
        timeStamp: Duration(milliseconds: 1510), buttons: kPrimaryButton,
      ));
      tester.binding.handlePointerEvent(const PointerMoveEvent(
        pointer: 42, device: 1, kind: stylus, position: Offset(580, 300),
        timeStamp: Duration(milliseconds: 1511), buttons: kPrimaryButton | kSecondaryStylusButton,
      ));
    });
    await tester.pump(const Duration(milliseconds: 520));
  }

  for (final consumed in [false, true]) {
    testWidgets('stylus clock touch preemption releases the dock consumed=$consumed', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records, settings: _settings.copyWith(
          eraserMode: EraserMode.stroke, fingerToPan: false, palmRejection: true));
      await lift(tester, await press(tester, const [Offset(540, 260), Offset(540, 340)]));
      final seed = ink()!;
      final first = records.lines.length;
      final finger = await tester.startGesture(const Offset(700, 400), pointer: 77);
      if (consumed) await tester.pump();
      final pen = await tester.createGesture(pointer: 42, kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await interruptBeforeCutoff(tester);
      final rows = records.lines.skip(first).where((row) => row['kind'] == 'input').toList();
      expect(rows.map((row) => (row['pointer'], row['phase'])), [(77, 'down'), (42, 'down'), (42, 'move')]);
      expect(rows.map((row) => row['input_id']).toSet(), hasLength(3));
      expect(rows.map((row) => row['frame_id']), everyElement(isA<int>()));
      expect(rows.map((row) => row['frame_id']).toSet(), hasLength(consumed ? 2 : 1));
      expect(rows[1]['frame_id'], rows.last['frame_id']);
      expect(selected(tester), core.Tool.draw);
      expect(ink(), isNull);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(CanvasDock), findsOneWidget);
      final blocked = find.ancestor(of: find.byType(CanvasDock), matching: find.byWidgetPredicate(
          (widget) => widget is IgnorePointer && widget.ignoring)).evaluate().isNotEmpty;
      await pen.up(timeStamp: const Duration(milliseconds: 1700));
      await finger.up(timeStamp: const Duration(milliseconds: 1710));
      await tester.pump();
      core.undo();
      expect(ink(), seed);
      core.undo();
      expect(core.canUndo(), isFalse);
      expect(blocked, isFalse);
    });
  }

  testWidgets('stylus clock secondary ends the erase before its first cutoff', (tester) async {
    final records = RunRecords(recordFrameMemory: false);
    await open(tester, records: records, settings: _settings.copyWith(eraserMode: EraserMode.stroke));
    await lift(tester, await press(tester, const [Offset(540, 260), Offset(540, 340)]));
    final seed = ink()!;
    final first = records.lines.length;
    final pen = await tester.createGesture(pointer: 42, kind: stylus);
    await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
    await interruptBeforeCutoff(tester);
    final rows = records.lines.skip(first).where((row) => row['kind'] == 'input').toList();
    expect(rows.map((row) => (row['phase'], row['os_event_us'])), [('down', 1000000), ('move', 1510000)]);
    expect(rows.map((row) => row['input_id']).toSet(), hasLength(2));
    expect(rows.map((row) => row['frame_id']).toSet(), hasLength(1));
    expect(rows.first['frame_id'], isA<int>());
    expect(selected(tester), core.Tool.draw);
    expect(ink(), isNull);
    await tester.pump(const Duration(milliseconds: 160));
    expect(find.byType(CanvasDock), findsOneWidget);
    final blocked = find.ancestor(of: find.byType(CanvasDock), matching: find.byWidgetPredicate(
        (widget) => widget is IgnorePointer && widget.ignoring)).evaluate().isNotEmpty;
    final mouse = await tester.startGesture(const Offset(700, 400), pointer: 77, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await pen.up(timeStamp: const Duration(milliseconds: 1700));
    await mouse.moveTo(const Offset(800, 400));
    await tester.pump();
    await mouse.up();
    await tester.pump();
    expect(ink()!.right, greaterThanOrEqualTo(800));
    core.undo();
    expect(ink(), isNull);
    core.undo();
    expect(ink(), seed);
    core.undo();
    expect(core.canUndo(), isFalse);
    expect(blocked, isFalse);
  });

  for (final erasing in [false, true]) {
    testWidgets('stylus clock competing mouse completes after interruption erasing=$erasing', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records, settings: _settings.copyWith(eraserMode: EraserMode.stroke));
      await lift(tester, await press(tester, const [Offset(540, 260), Offset(540, 340)]));
      final seed = ink()!;
      final first = records.lines.length;
      final pen = await tester.createGesture(pointer: 42, kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump();
      await tester.pump(delay);
      expect(selected(tester), core.Tool.eraseStroke);
      if (erasing) {
        await pen.moveTo(const Offset(512, 300), timeStamp: const Duration(milliseconds: 1510));
        await tester.pump();
      }
      await pen.moveTo(Offset(erasing ? 580 : 504, 300),
          timeStamp: Duration(milliseconds: erasing ? 1520 : 1016));
      final mouse = await tester.startGesture(const Offset(700, 400), pointer: 77, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await pen.up(timeStamp: const Duration(milliseconds: 1540));
      await mouse.moveTo(const Offset(800, 400));
      await tester.pump();
      await mouse.up();
      await tester.pump();
      expect(selected(tester), core.Tool.draw);
      expect(ink()!.right, greaterThanOrEqualTo(800));
      final rows = records.lines.skip(first).where((row) => row['kind'] == 'input').toList();
      final owner = rows.where((row) => row['pointer'] == 42).toList();
      final other = rows.where((row) => row['pointer'] == 77).toList();
      expect(other.map((row) => row['phase']), ['down', 'move', 'up']);
      expect(other.map((row) => row['gesture']), everyElement('draw'));
      expect(other.map((row) => row['frame_id']).toSet(), hasLength(3));
      expect(owner.map((row) => row['phase']), ['down', if (erasing) 'move', 'move', 'up']);
      expect(rows.map((row) => row['frame_id']), everyElement(isA<int>()));
      expect(owner[owner.length - 2]['frame_id'], other.first['frame_id']);
      expect(owner[owner.length - 2]['gesture'], erasing ? 'draw' : 'ignored');
      expect(owner.last['gesture'], 'ignored');
      core.undo();
      if (erasing) {
        expect(ink(), isNull);
        core.undo();
      }
      expect(ink(), seed);
      core.undo();
      expect(core.canUndo(), isFalse);
    });
  }

  for (final end in ['secondary', 'competing', 'tool', 'inactive']) {
    testWidgets('stylus clock armed interruption keeps input joins for $end', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records, settings: _settings.copyWith(palmRejection: false));
      final pen = await tester.createGesture(pointer: 42, kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump();
      await tester.pump(delay);
      expect(selected(tester), core.Tool.erasePart);
      await pen.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
      switch (end) {
        case 'secondary':
          await pen.updateWithCustomEvent(const PointerMoveEvent(
            pointer: 42, kind: stylus, position: Offset(504, 300),
            timeStamp: Duration(milliseconds: 1033), buttons: kPrimaryButton | kSecondaryStylusButton,
          ));
        case 'competing':
          final other = await tester.startGesture(const Offset(700, 400), pointer: 77);
          await other.cancel();
        case 'tool':
          await tool(tester, 'Highlighter');
        case 'inactive':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      await tester.pump();
      await pen.up(timeStamp: const Duration(milliseconds: 1066));
      await tester.pump();
      expect(selected(tester), end == 'tool' ? core.Tool.highlight : core.Tool.draw);
      expect(ink(), isNull);
      expect(core.canUndo(), isFalse);
      final rows = records.lines.where((row) => row['kind'] == 'input' && row['pointer'] == 42).toList();
      expect(rows.map((row) => row['phase']), ['down', 'move', 'up']);
      expect(rows.map((row) => row['input_id']).toSet(), hasLength(3));
      expect(rows.map((row) => row['frame_id']), everyElement(isA<int>()));
      expect(rows[1]['frame_id'], isNot(rows.first['frame_id']));
      expect(rows[1]['gesture'], 'ignored');
    });
  }

  for (final (wait, time) in [(17, 1500), (550, 1016)]) {
    testWidgets('stylus clock respects delivery and equal drift $wait/$time', (tester) async {
      await open(tester);
      final pen = await tester.createGesture(kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await pen.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
      await tester.pump(Duration(milliseconds: wait));
      await pen.moveTo(start + const Offset(80, 0), timeStamp: Duration(milliseconds: time));
      await pen.up(timeStamp: const Duration(milliseconds: 1510));
      await tester.pump();
      expect(ink()!.left, lessThanOrEqualTo(start.dx));
      core.undo();
      expect(ink(), isNull);
    });
  }

  for (final (time, erases) in [(1499, false), (1500, true)]) {
    testWidgets('stylus clock batches motion and release at $time ms', (tester) async {
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, records: records, settings: _settings.copyWith(eraserMode: EraserMode.stroke));
      await lift(tester, await press(tester, const [Offset(492, 260), Offset(492, 340)]));
      final behind = ink()!;
      await lift(tester, await press(tester, const [Offset(540, 260), Offset(540, 340)]));
      final seed = ink()!;
      final first = records.lines.length;
      final pen = await tester.createGesture(kind: stylus);
      await pen.down(start, timeStamp: const Duration(milliseconds: 1000));
      await tester.pump();
      await tester.pump(delay);
      expect(selected(tester), core.Tool.eraseStroke);
      await pen.moveTo(start + const Offset(4, 0), timeStamp: const Duration(milliseconds: 1016));
      await pen.moveTo(start + const Offset(80, 0), timeStamp: Duration(milliseconds: time));
      await pen.up(timeStamp: const Duration(milliseconds: 1510));
      await tester.pump();
      final rows = records.lines.skip(first).where((row) => row['kind'] == 'input').toList();
      expect(rows.map((row) => row['phase']), ['down', 'move', 'move', 'up']);
      expect(rows.map((row) => row['input_id']).toSet(), hasLength(4));
      expect(rows.map((row) => row['frame_id']), everyElement(isA<int>()));
      expect(rows.skip(1).map((row) => row['frame_id']).toSet(), hasLength(1));
      expect(rows.first['frame_id'], isNot(rows.last['frame_id']));
      final frames = records.lines.where((row) => row['kind'] == 'frame');
      expect(frames.singleWhere((row) => row['frame_id'] == rows.first['frame_id'])['samples'], 1);
      expect(frames.singleWhere((row) => row['frame_id'] == rows.last['frame_id'])['samples'], 3);
      expect(selected(tester), core.Tool.draw);
      expect(core.debugSessionStats().strokeCount, erases ? BigInt.one : BigInt.from(3));
      if (erases) expect(ink()!.right, lessThan(start.dx));
      core.undo();
      expect(ink(), seed);
      core.undo();
      expect(ink(), behind);
      core.undo();
      expect(core.canUndo(), isFalse);
      expect(ink(), isNull);
    });
  }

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

  for (final pan in [false, true]) {
    testWidgets('injected tablet pen survives queued palm motion and navigation, finger pan=$pan', (tester) async {
      tester.view.display.refreshRate = 120;
      addTearDown(tester.view.display.reset);
      final records = RunRecords(recordFrameMemory: false);
      await open(tester, size: _tablet, records: records,
          settings: _settings.copyWith(palmRejection: true, fingerToPan: pan));
      final initialView = core.navigationRevision();
      Duration at(int ms) => Duration(milliseconds: ms);
      Future<TestGesture> contact(int id, Offset point, int ms, {PointerDeviceKind kind = PointerDeviceKind.touch}) async {
        final gesture = await tester.createGesture(pointer: id, kind: kind);
        await gesture.down(point, timeStamp: at(ms));
        return gesture;
      }

      const rest = Offset(300, 760);
      final early = pan ? null : await contact(71, rest, 998);
      if (early != null) await early.moveBy(const Offset(24, 0), timeStamp: at(999));
      final pen = await contact(42, const Offset(240, 400), 1000, kind: stylus);
      final palm = early ?? await contact(71, rest, 1001);
      for (var i = 1; i <= 96; i++) {
        await pen.moveTo(Offset(240.0 + 3 * i, 400), timeStamp: at(1000 + 2 * i));
        await palm.moveTo(Offset(300.0 + i, 760), timeStamp: at(1001 + 2 * i));
      }
      if (pan) {
        await pen.cancel(timeStamp: at(1200));
      } else {
        await pen.up(timeStamp: at(1200));
      }
      await palm.cancel(timeStamp: at(1201));
      final quiet = await contact(72, rest, 1447);
      await quiet.moveBy(const Offset(80, 0), timeStamp: at(1448));
      await quiet.up(timeStamp: at(1449));
      await tester.pump();

      final batch = records.lines.where((row) => row['kind'] == 'input').toList();
      expect(batch, hasLength(pan ? 199 : 200));
      expect(batch.map((row) => row['input_id']).toSet(), hasLength(batch.length));
      expect(batch.map((row) => row['frame_id']), everyElement(isA<int>()));
      expect(batch.map((row) => row['frame_id']).toSet(), hasLength(1));
      expect(batch.map((row) => row['refresh_hz']), everyElement(120.0));
      final writing = batch.where((row) => row['input_type'] == 'pen');
      expect(writing.map((row) => row['phase']), ['down', ...List.filled(96, 'move'), pan ? 'cancel' : 'up']);
      expect(writing.map((row) => row['gesture']), everyElement('draw'));
      final rejected = batch.where((row) => row['input_type'] == 'finger' && (row['os_event_us'] as int) > 1000000);
      expect(rejected, hasLength(pan ? 101 : 100));
      expect(rejected.map((row) => row['gesture']), everyElement('ignored'));
      final afterStroke = initialView + BigInt.one;
      expect(core.navigationRevision(), afterStroke);
      expect(core.debugSessionStats().undoLen, BigInt.one);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      final line = ink()!;
      expect(line.contains(const Offset(240, 400)), isTrue);
      expect(line.contains(const Offset(528, 400)), isTrue);
      expect(line.bottom, lessThan(410));

      final first = await contact(73, rest, 1450);
      final second = pan ? null : await contact(74, const Offset(520, 760), 1451);
      await first.moveBy(const Offset(40, 0), timeStamp: at(1452));
      if (second != null) await second.up(timeStamp: at(1453));
      await first.up(timeStamp: at(1454));
      await tester.pump();
      final cameraChanges = pan ? BigInt.one : BigInt.two;
      expect(core.navigationRevision(), afterStroke + cameraChanges);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      final moved = ink()!;
      expect(moved, isNot(line));

      final next = await contact(43, const Offset(300, 650), 1500, kind: stylus);
      await next.moveTo(const Offset(500, 650), timeStamp: at(1510));
      await next.up(timeStamp: at(1520));
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.two);
      expect(core.debugSessionStats().undoLen, BigInt.two);
      expect(ink()!.contains(const Offset(500, 650)), isTrue);
      expect(records.retainedCounts['live_pointers'], 0);
      core.undo();
      expect(ink(), moved);
      core.undo();
      expect(ink(), isNull);
      expect(core.canUndo(), isFalse);
    });
  }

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
    testWidgets('Shapes presets, Fill and Highlighter hold at ${size.width}', (tester) => on(TargetPlatform.linux, () async {
      await open(tester, size: size);
      await tool(tester, 'Shapes');
      await tool(tester, 'Shapes');
      final panel = tester.getRect(find.byType(DrawingStylePopover));
      expect(panel.intersect(Offset.zero & size), panel);
      expect(panel.overlaps(tester.getRect(find.byType(CanvasDock))), isFalse);
      await tool(tester, 'Red');
      await tester.ensureVisible(find.byTooltip('8 px'));
      await tool(tester, '8 px');
      await tester.pump(CanvasPrefs.brushSaveDelay);
      await tester.pump();
      expect((saved.penColor, saved.penWidth), (0xFFD93025, 8.0));
      await tool(tester, 'Shapes settings');
      await tester.ensureVisible(find.text('Fill'));
      await tester.tap(find.text('Fill'));
      await tester.pump();
      await tester.pump();
      expect(saved.shapeFill, isTrue);
      expect(saved.shapeFillOpacity, 25);
      final opacity = find.descendant(of: find.byKey(const ValueKey('tool-settings-panel')), matching: find.byType(Slider));
      for (final percent in [0, 25, 50, 100]) {
        tester.widget<Slider>(opacity).onChanged!(percent.toDouble());
        await tester.pump();
        await tester.pump();
        expect(saved.shapeFillOpacity, percent);
        expect(find.text('$percent%'), findsOneWidget);
      }
      await tester.ensureVisible(find.text('Arrow'));
      await tester.tap(find.text('Arrow'));
      await tester.pump();
      await tool(tester, 'Shapes');
      await tool(tester, 'Shapes settings');
      final fill = tester.widget<CompactSwitchTile>(find.widgetWithText(CompactSwitchTile, 'Fill'));
      expect(fill.onChanged, isNull);
      expect(fill.value, isFalse);
      expect(saved.shapeFill, isTrue);
      await tool(tester, 'Shapes');
      await tool(tester, 'Highlighter');
      await tool(tester, 'Highlighter');
      await tool(tester, 'Highlighter settings');
      await tester.ensureVisible(find.text('Hold to straighten'));
      await tester.tap(find.text('Hold to straighten'));
      await tester.pump();
      await tester.pump();
      expect(saved.highlighterHoldToStraighten, isTrue);
      expect(saved.holdToStraighten, isTrue);
      expect(tester.takeException(), isNull);
    }));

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

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.stylus]) {
    testWidgets('queued $kind motion prevents straightening the previous tip', (tester) => on(TargetPlatform.linux, () async {
      await open(tester);
      final pen = await press(tester, roughBox(const Rect.fromLTRB(500, 300, 760, 480)), kind: kind);
      await tester.pump(_hold - const Duration(milliseconds: 50));
      await pen.moveTo(const Offset(900, 600), timeStamp: const Duration(milliseconds: 880));
      await tester.pump(const Duration(milliseconds: 60));
      expect(ring(), findsNothing);
      await lift(tester, pen);
      expect(ink()!.right, greaterThan(850));
      core.undo();
      expect(core.canUndo(), isFalse);
    }));
  }

  testWidgets('a warm-up move gets the full hold even with a repeated frame timestamp', (tester) async {
    final held = <Offset>[];
    final hold = HoldToStraighten(held.add)..down(Offset.zero);
    final tip = ValueNotifier(const Offset(20, 0));
    addTearDown(tip.dispose);
    await tester.pumpWidget(ValueListenableBuilder<Offset>(
      valueListenable: tip,
      builder: (context, value, child) {
        hold.move(value);
        return const SizedBox.shrink();
      },
    ));
    await tester.pump(const Duration(milliseconds: 400));
    tip.value = const Offset(60, 0);
    tester.binding.scheduleWarmUpFrame();
    const tick = Duration(milliseconds: 1);
    await tester.pump(_hold - tick);
    expect(held, isEmpty);
    await tester.pump(tick);
    expect(held, const [Offset(60, 0)]);
  });

  testWidgets('continuing after a warm-up move keeps the entire stroke in one undo', (tester) async {
    await open(tester);
    final mouse = await press(tester, const [Offset(400, 400), Offset(600, 400)]);
    await mouse.moveTo(const Offset(800, 400), timeStamp: const Duration(milliseconds: 404));
    Timer(const Duration(milliseconds: 400), () => tester.binding.scheduleWarmUpFrame());
    await tester.pump(const Duration(milliseconds: 460));
    expect(ring(), findsNothing);
    await mouse.moveTo(const Offset(950, 560), timeStamp: const Duration(milliseconds: 464));
    await tester.pump(const Duration(milliseconds: 4));
    await lift(tester, mouse);
    expect(ink()!.bottom, greaterThan(530));
    core.undo();
    expect(ink(), isNull);
    expect(core.canUndo(), isFalse);
  });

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
      await pen.moveTo(box.topLeft + const Offset(1, 2), timeStamp: const Duration(milliseconds: 1440));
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

  testWidgets('only an enabled full hold straightens a highlight and undo returns to freehand', (tester) => on(TargetPlatform.linux, () async {
    final path = [for (var i = 0; i <= 60; i++) Offset(500 + 4.0 * i, 300 + 3 * math.sin(math.pi * i / 30))];
    Rect? freehand;
    for (final (enabled, wait, straight) in [
      (false, _hold, false),
      (true, _hold ~/ 2, false),
      (true, _hold, true),
    ]) {
      await open(tester, settings: _settings.copyWith(
        holdToStraighten: !enabled, highlighterHoldToStraighten: enabled,
      ));
      await tool(tester, 'Highlighter');
      final gesture = await press(tester, path);
      await tester.pump(wait);
      await tester.pump();
      expect(ring(), straight ? findsOneWidget : findsNothing);
      await lift(tester, gesture);
      await tester.pump(_hold);
      final result = ink()!;
      if (straight) {
        expect(result.height, lessThan(freehand!.height));
        core.undo();
        expect(ink(), freehand);
        core.redo();
        expect(ink(), result);
        core.undo();
      } else {
        freehand ??= result;
        expect(result, freehand);
      }
      core.undo();
      expect(core.canUndo(), isFalse);
      expect(ink(), isNull);
    }
  }));

  testWidgets('a stylus excursion and return restart the highlight hold even at equal timestamps', (tester) async {
    Future<Rect> draw({required bool enabled, required bool excursion}) async {
      await open(tester, settings: _settings.copyWith(highlighterHoldToStraighten: enabled, holdToErase: false));
      await tool(tester, 'Highlighter');
      const tip = Offset(650, 300);
      final gesture = await press(tester, const [start, tip], kind: stylus);
      await tester.pump(_hold - const Duration(milliseconds: 40));
      const stamp = Duration(milliseconds: 420);
      if (excursion) await gesture.moveTo(const Offset(730, 420), timeStamp: stamp);
      await gesture.moveTo(tip, timeStamp: stamp);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ring(), findsNothing);
      await gesture.moveTo(const Offset(850, 350), timeStamp: const Duration(milliseconds: 475));
      await gesture.up(timeStamp: const Duration(milliseconds: 476));
      await tester.pump();
      await tester.pump(_hold);
      expect(ring(), findsNothing);
      final result = ink()!;
      expect(result.right, greaterThanOrEqualTo(850));
      core.undo();
      expect(ink(), isNull);
      expect(core.canUndo(), isFalse);
      return result;
    }

    final direct = await draw(enabled: false, excursion: false);
    final freehand = await draw(enabled: false, excursion: true);
    expect(freehand.bottom, greaterThan(direct.bottom));
    expect(await draw(enabled: true, excursion: true), freehand);
  });

  testWidgets('a queued highlight lift prevents the hold timer from straightening', (tester) async {
    await open(tester, settings: _settings.copyWith(highlighterHoldToStraighten: true));
    await tool(tester, 'Highlighter');
    final gesture = await press(tester, const [start, Offset(590, 335), Offset(680, 300)]);
    await gesture.up();
    await tester.pump(_hold * 2);
    expect(ring(), findsNothing);
    expect(ink()!.height, greaterThan(saved.highlighterWidth));
    core.undo();
    expect(ink(), isNull);
  });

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
