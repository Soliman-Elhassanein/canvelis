import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:canvelis/screens/canvas_dock.dart';

import '../../support/controller_sequences.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/recording_engine.dart';

List<(int, bool)> committedRuns(Size size) {
  core.invalidateTiles();
  final frame = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(16_667));
  return [
    for (final tile in frame.tiles)
      for (final run in tile.changedStyles ?? const <Never>[]) (run.color, run.isHighlighter),
  ];
}

Finder get bar => find.byType(SelectionActionBar);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late DeviceSettings saved;

  Future<void> onLinux(Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> open(WidgetTester tester, Size size, DeviceSettings settings, {Sequence? log}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = settings;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(inkLayer: false, settings: settings,
        engine: log == null ? null : (engine) => RecordingEngine(engine, log),
        onUpdateSettings: (next) async => saved = next),
    ));
    await tester.pump();
  }

  Future<void> path(WidgetTester tester, List<Offset> points) async {
    final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (final p in points.skip(1)) {
      await gesture.moveTo(p);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
  }

  Future<void> drawAndSelect(WidgetTester tester, Offset from, Offset to) async {
    await path(tester, [from, Offset.lerp(from, to, 0.5)!, to]);
    await tapDockTool(tester, 'Select');
    await tester.pump();
    final r = Rect.fromPoints(from, to).inflate(20);
    await path(tester, [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft, r.topLeft.translate(0, 1)]);
  }

  const settings = DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});
  const desktop = Size(1440, 900);

  testWidgets('one stroke moves once and keeps its layer menu and selection', (tester) => onLinux(() async {
    final log = Sequence()..step('open');
    await open(tester, desktop, settings, log: log);
    await path(tester, [const Offset(720, 330), const Offset(720, 570)]);
    await drawAndSelect(tester, const Offset(650, 450), const Offset(790, 450));
    expect(core.selectionCount(), 1);
    await tester.tap(find.byTooltip('Layer: move up or down'));
    await tester.pump();
    expect(find.text('1 stroke · on top'), findsOneWidget);
    InkWell row(String step) => tester.widget<InkWell>(find.byKey(ValueKey('layer-$step')));
    expect(row('up').onTap, isNull);
    log.step('move');
    await tester.tap(find.byKey(const ValueKey('layer-down')));
    await tester.pump();
    expect(log.steps.last.calls.where((call) => call.startsWith('reorder')), ['reorderSelection(down) -> true']);
    expect(core.selectionCount(), 1);
    expect(find.text('1 stroke · at the bottom'), findsOneWidget);
    expect(row('down').onTap, isNull);
    expect(row('up').onTap, isNotNull);
  }));

  testWidgets('a selected image has no rotate target and Pen switches tools to write on it',
      (tester) => onLinux(() async {
    final semantics = tester.ensureSemantics();
    await open(tester, desktop, settings);
    final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
    final ticket = core.beginAddImages();
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: png!, budgetLeft: core.addBudget(ticket: ticket)));
    final outcome = core.addImages(ticket: ticket, items: [intake!.item!]);
    await tester.tap(find.byTooltip('Select'));
    core.selectEmbeds(ids: outcome.added);
    await tester.pump();
    await openPill(tester, outcome.added.single);
    expect(bar, findsNothing);
    expect(find.bySemanticsLabel('Rotate selection'), findsNothing);
    expect(gripOf(outcome.added.single), findsOneWidget);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsNothing);
    expect(core.selectionCount(), 0);
    expect(bar, findsNothing);
    semantics.dispose();
  }));

  testWidgets('Select button chooses lasso or rectangle and remembers it', (tester) => onLinux(() async {
    final semantics = tester.ensureSemantics();
    await open(tester, desktop, settings);
    expect(find.bySemanticsLabel(RegExp(r'^Select, lasso')), findsOneWidget);
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    expect(find.byType(SelectModePopover), findsNothing, reason: 'the first tap only selects the tool');
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    expect(find.byType(SelectModePopover), findsOneWidget);
    final rectangle = find.bySemanticsLabel('Select with Rectangle');
    expect(rectangle.hitTestable(), findsOneWidget);
    expect(tester.getSize(rectangle).width, greaterThanOrEqualTo(48));
    expect(tester.getSize(rectangle).height, 32);
    await tester.tap(rectangle);
    await tester.pump();
    expect(find.byType(SelectModePopover), findsNothing);
    expect(saved.selectMode, core.SelectMode.rectangle);
    expect(find.bySemanticsLabel(RegExp(r'^Select, rectangle')), findsOneWidget);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('the action bar stays on screen and clear of the top card and dock', (tester) => onLinux(() async {
    for (final size in const [Size(375, 740), Size(820, 1180), Size(1180, 820), desktop]) {
      for (final position in ToolPosition.values) {
        await open(tester, size, DeviceSettings(penPopupShown: true, defaultToolPosition: position, seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}));
        final c = size.center(Offset.zero);
        for (final y in [150.0, c.dy, size.height - 170]) {
          if (y != 150) {
            core.clearSelection();
            await tapDockTool(tester, 'Pen');
            await tester.pump();
          }
          final palette = tester.getRect(find.byKey(const ValueKey('floating-palette')));
          final start = Offset(c.dx - 60, y);
          final lineY = (start - palette.center).distance < palette.width / 2 ? palette.bottom + 12 : y;
          await drawAndSelect(tester, Offset(start.dx, lineY), Offset(c.dx + 60, lineY));
          final why = '$size, dock $position, line at $lineY';
          expect(core.selectionCount(), 1, reason: why);
          expect(bar, findsOneWidget, reason: why);
          final rect = tester.getRect(bar);
          expect(Offset.zero & size, _contains(rect), reason: why);
          expect(rect.overlaps(tester.getRect(find.byType(CanvasTopBar))), isFalse, reason: why);
          expect(rect.overlaps(tester.getRect(find.byType(CanvasDock))), isFalse, reason: why);
          for (final button in tester.widgetList<IconButton>(find.descendant(of: bar, matching: find.byType(IconButton)))) {
            expect(button.tooltip, isNotNull);
          }
          expect(tester.getSize(find.byTooltip('Clone (Ctrl+D)')).width, greaterThanOrEqualTo(48));
          expect(tester.getSize(find.byTooltip('Clone (Ctrl+D)')).height, greaterThanOrEqualTo(48));
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  CanvasPainter painter(WidgetTester tester) => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((widget) => widget.painter).whereType<CanvasPainter>().single;

  testWidgets('one pump after Clone the move handle and ink follow the entire drag at 0.45158x',
      (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    core.zoomAt(x: 720, y: 450, factor: 0.45158);
    await tester.pump();
    await drawAndSelect(tester, const Offset(600, 450), const Offset(800, 450));
    final move = find.bySemanticsLabel(RegExp('^Move selection'));
    final original = tester.getCenter(move);
    await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
    await tester.pump();
    final start = tester.getCenter(move);
    expect((start - original - const Offset(24, 24)).distance, lessThan(0.01));
    final before = core.visibleTiles().last.bounds;
    Offset displacement(int step) => Offset(-2.0 * step, 70 * step / 60 + math.sin(step / 5) * 20);
    final delta = displacement(60);
    await path(tester, [start, for (var i = 1; i <= 60; i++) start + displacement(i)]);
    expect((tester.getCenter(move) - start - delta).distance, lessThan(0.01));
    final after = core.visibleTiles().last.bounds;
    expect((Offset(after[0] - before[0], after[1] - before[1]) - delta).distance, lessThan(0.01));
    Rect selectionBounds() {
      final [left, top, right, bottom] = painter(tester).frame.selection!.bounds;
      return Rect.fromLTRB(left, top, right, bottom);
    }

    final committed = selectionBounds();
    final next = tester.getCenter(move);
    final interrupted = await tester.startGesture(next, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await interrupted.moveTo(next + displacement(25));
    await tester.pump();
    expect((selectionBounds().center - committed.center - displacement(25)).distance, lessThan(0.01));
    await interrupted.cancel();
    await tester.pump();
    expect(selectionBounds(), committed);
    expect(tester.getCenter(move), next);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('losing focus during a clone drag restores lifted ink exactly once before pointer up',
      (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    for (var i = 0; i < 64; i++) {
      final id = BigInt.from(i + 1);
      final start = BigInt.from(i * 40000);
      final y = 418.0 + i;
      core.pointerDown(id: id, x: 600, y: y, tUs: start);
      core.pointerMove(id: id, x: 800, y: y, tUs: start + BigInt.from(16000));
      core.pointerUp(id: id, tUs: start + BigInt.from(32000));
    }
    await tester.pump();
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await path(tester, const [Offset(560, 380), Offset(840, 380), Offset(840, 520), Offset(560, 520), Offset(560, 381)]);
    expect(core.selectionCount(), 64);
    await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
    await tester.pump();
    final pictures = painter(tester).presenter as FlutterPresenter;
    final drag = await tester.startGesture(const Offset(724, 474), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await drag.moveBy(const Offset(20, 10));
    await tester.pump();
    expect(painter(tester).frame.selection?.moved, orderedEquals([20.0, 10.0]));
    final before = pictures.debugLiftedReused;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(pictures.debugLastSelectionDropped, isTrue);
    final restored = pictures.debugLiftedReused;
    expect(restored, greaterThan(before));
    expect(pictures.debugLastChangedMeshTiles, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await drag.up();
    await tester.pump();
    expect(pictures.debugLiftedReused, restored);
    expect(core.selectionCount(), 64);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('buttons and keys edit the selection; long press offers Paste once something is copied',
    (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    await drawAndSelect(tester, const Offset(600, 450), const Offset(800, 450));
    expect(core.selectionCount(), 1);
    await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
    await tester.pump();
    expect(core.selectionCount(), 1, reason: 'the clone is selected');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    expect(core.selectionCount(), 0);
    expect(bar, findsNothing);

    final empty = await tester.startGesture(const Offset(1000, 200), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 600));
    await empty.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Paste'), findsNothing);

    await path(tester, const [Offset(560, 400), Offset(840, 400), Offset(840, 500), Offset(560, 500), Offset(560, 401)]);
    expect(core.selectionCount(), 2, reason: 'the original and the first clone, 24 px lower');
    await tester.tap(find.byTooltip('Cut (Ctrl+X)'));
    await tester.pump();
    expect(core.selectionCount(), 0);
    expect(core.canPaste(), isTrue);

    final moved = await tester.startGesture(const Offset(1000, 200), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 100));
    await moved.moveTo(const Offset(1020, 200));
    await tester.pump(const Duration(milliseconds: 600));
    await moved.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Paste'), findsNothing, reason: 'moving 8 px or more cancels the long press');
    core.clearSelection();

    final still = await tester.startGesture(const Offset(1000, 200), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Paste'), findsOneWidget);
    await still.up();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Paste'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(core.selectionCount(), 2, reason: 'the pasted strokes are selected');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(core.selectionCount(), 0);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('picking the pen size already in use still resizes a selection; Ctrl+V switches to Select',
    (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('8 px'));
    await tester.pump();
    await path(tester, const [Offset(600, 450), Offset(700, 450), Offset(800, 450)]);
    final thick = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.from(16_667));
    expect(thick.tiles, isNotEmpty);
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await path(tester, const [Offset(580, 420), Offset(820, 420), Offset(820, 480), Offset(580, 480), Offset(580, 421)]);
    core.clearSelection();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('3 px'));
    await tester.pump();
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await path(tester, const [Offset(580, 420), Offset(820, 420), Offset(820, 480), Offset(580, 480), Offset(580, 421)]);
    expect(core.selectionCount(), 1);
    final before = await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16)));
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('3 px'));
    await tester.pump();
    expect(await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16))), isNot(before),
      reason: 'the 8 px line became 3 px');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    core.clearSelection();
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(core.selectionCount(), 1);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool, core.Tool.select,
      reason: 'paste switched to the Select tool');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('long-press Paste keeps an existing selection intact', (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    await drawAndSelect(tester, const Offset(600, 450), const Offset(800, 450));
    await tester.tap(find.byTooltip('Copy (Ctrl+C)'));
    await tester.pump();
    expect(core.selectionCount(), 1);
    expect(core.canPaste(), isTrue);

    final press = await tester.startGesture(const Offset(1000, 200), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Paste'), findsOneWidget);
    await press.up();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tapAt(const Offset(100, 100));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Paste'), findsNothing);
    expect(core.selectionCount(), 1, reason: 'long press did not run tap selection or clear the selection');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('Pen with a selection recolors the selected pen strokes, not the pen', (tester) => onLinux(() async {
    await open(tester, desktop, settings);
    await drawAndSelect(tester, const Offset(600, 450), const Offset(800, 450));
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.text('Selected pen strokes'), findsOneWidget);
    expect(bar, findsNothing, reason: 'the bar hides while the controls are open');
    expect(find.text('When highlighters overlap'), findsNothing);
    await tester.tap(find.byTooltip('Red'));
    await tester.pump();
    expect(committedRuns(desktop), [(0xFFD93025, false)]);
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penColor, 0xFF202020, reason: 'the pen keeps its own color');

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.text('Selected highlighter strokes'), findsOneWidget);
    await tester.tap(find.byTooltip('Green'));
    await tester.pump();
    expect(committedRuns(desktop), [(0xFFD93025, false)], reason: 'no highlighter strokes are selected');

    core.clearSelection();
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await path(tester, const [Offset(600, 600), Offset(700, 600), Offset(800, 600)]);
    expect(committedRuns(desktop), [(0xFFD93025, false), (0xFF202020, false)],
      reason: 'new writing uses the pen color from before the recolor');
    await tester.pumpWidget(const SizedBox.shrink());
  }));
}

Matcher _contains(Rect inner) => predicate<Rect>(
  (outer) => outer.contains(inner.topLeft) && outer.contains(inner.bottomRight - const Offset(0.01, 0.01)),
  'contains $inner');
