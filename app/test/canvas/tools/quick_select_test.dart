import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  const size = Size(1440, 900);
  const settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

  Future<void> onLinux(Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> open(WidgetTester tester, [DeviceSettings start = settings]) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false, settings: start, onUpdateSettings: (next) async => next,
    )));
    await tester.pump();
  }

  Future<TestGesture> leftDown(WidgetTester tester, Offset at) async {
    final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    await tester.pump();
    return gesture;
  }

  Future<TestGesture> rightDown(WidgetTester tester, Offset at) async {
    final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await tester.pump();
    return gesture;
  }

  Future<void> move(WidgetTester tester, TestGesture gesture, Offset to) async {
    await gesture.moveTo(to);
    await tester.pump();
  }

  List<(int, bool)> committedRuns() {
    core.invalidateTiles();
    final frame = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(16_667));
    return [
      for (final tile in frame.tiles)
        for (final run in tile.changedStyles ?? const <Never>[]) (run.color, run.isHighlighter),
    ];
  }

  core.Tool activeTool(WidgetTester tester) =>
    tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

  bool handSelected(WidgetTester tester) =>
    tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected;

  testWidgets('middle click selects Hand on release and leaves it selected on a second click',
      (tester) => onLinux(() async {
    await open(tester);
    for (final size in [
      const Size(375, 740),
      const Size(820, 1180),
      const Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await tester.pump();
      if (handSelected(tester)) {
        await tapDockTool(tester, 'Pen');
        await tester.pump();
      }
      const at = Offset(270, 320);
      final middle = await tester.startGesture(at,
        kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await tester.pump();
      expect(handSelected(tester), isFalse);
      await middle.moveBy(const Offset(0.5, 0));
      await middle.up();
      await tester.pump();
      expect(handSelected(tester), isTrue);
      expect(core.canUndo(), isFalse);

      final again = await tester.startGesture(at,
        kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
      await again.up();
      await tester.pump();
      expect(handSelected(tester), isTrue);
      expect(tester.takeException(), isNull);
    }
  }));

  testWidgets('cancel, chording, overlapping presses, a return drag, and secondary stylus leave Hand inactive',
      (tester) => onLinux(() async {
    await open(tester);
    const at = Offset(600, 450);
    Future<TestGesture> middleDown() => tester.startGesture(at,
      kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);

    final cancelled = await middleDown();
    await cancelled.cancel();
    await tester.pump();
    expect(handSelected(tester), isFalse);

    const chordPointer = 42;
    final chord = await tester.startGesture(at, pointer: chordPointer,
      kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await chord.updateWithCustomEvent(const PointerMoveEvent(
      pointer: chordPointer,
      device: 1,
      kind: PointerDeviceKind.mouse,
      position: at,
      buttons: kPrimaryMouseButton | kMiddleMouseButton,
    ));
    await chord.up();
    await tester.pump();
    expect(handSelected(tester), isFalse);

    final first = await middleDown();
    final second = await middleDown();
    await first.up();
    await second.up();
    await tester.pump();
    expect(handSelected(tester), isFalse);

    final drag = await middleDown();
    await drag.moveBy(const Offset(40, 0));
    await drag.moveTo(at);
    await drag.up();
    await tester.pump();
    expect(handSelected(tester), isFalse);

    final stylus = await tester.startGesture(at,
      kind: PointerDeviceKind.stylus, buttons: kSecondaryStylusButton);
    await stylus.up();
    await tester.pump();
    expect(handSelected(tester), isFalse);

    final middle = await middleDown();
    await middle.up();
    await tester.pump();
    expect(handSelected(tester), isTrue);
  }));

  for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
    testWidgets('$kind side buttons never ink and only secondary quick selects', (tester) => onLinux(() async {
      await open(tester);
      const at = Offset(600, 450);
      for (final button in [kPrimaryStylusButton, kPrimaryButton | kPrimaryStylusButton, kSecondaryStylusButton]) {
        final pen = await tester.startGesture(at, kind: kind, buttons: button);
        await tester.pump();
        expect(activeTool(tester), button == kSecondaryStylusButton ? core.Tool.select : core.Tool.draw);
        await pen.moveBy(const Offset(50, 0));
        await pen.up();
        await tester.pump();
        await tester.pump();
        expect(core.canUndo(), isFalse);
      }
    }));
  }

  testWidgets('a pointer-only pen cancel releases the canvas for the next stroke', (tester) => onLinux(() async {
    await open(tester);
    const at = Offset(600, 450);
    final pen = await tester.startGesture(at, pointer: 42, kind: PointerDeviceKind.invertedStylus);
    await tester.pump();
    await pen.updateWithCustomEvent(const PointerCancelEvent(pointer: 42));
    await tester.pump();
    final before = core.debugSessionStats().strokeCount;
    final mouse = await leftDown(tester, at);
    await move(tester, mouse, at + const Offset(80, 0));
    await mouse.up();
    await tester.pump();
    expect(core.debugSessionStats().strokeCount, before + BigInt.one);
  }));

  testWidgets('a right drag selects and keeps the Select tool until the selection clears', (tester) => onLinux(() async {
    await open(tester);
    final pen = await leftDown(tester, const Offset(600, 450));
    await move(tester, pen, const Offset(700, 450));
    await move(tester, pen, const Offset(800, 450));
    await pen.up();
    await tester.pump();
    expect(committedRuns(), isNotEmpty, reason: 'a line was drawn first');

    final right = await rightDown(tester, const Offset(580, 420));
    expect(activeTool(tester), core.Tool.select,
      reason: 'the Select tool shows in the dock while the right button is held');
    await move(tester, right, const Offset(820, 420));
    await move(tester, right, const Offset(820, 480));
    await move(tester, right, const Offset(580, 480));
    await right.up();
    await tester.pump();
    expect(core.selectionCount(), 1, reason: 'the right drag selected the line');
    expect(committedRuns(), isNotEmpty, reason: 'the right drag drew nothing');
    expect(activeTool(tester), core.Tool.select,
      reason: 'releasing keeps the Select tool while something is selected');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump();
    expect(core.selectionCount(), 0);
    expect(activeTool(tester), core.Tool.draw, reason: 'the interrupted pen comes back once nothing is selected');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('a right click without a drag picks the stroke under the cursor', (tester) => onLinux(() async {
    await open(tester);
    final pen = await leftDown(tester, const Offset(600, 450));
    await move(tester, pen, const Offset(700, 450));
    await move(tester, pen, const Offset(800, 450));
    await pen.up();
    await tester.pump();

    final right = await rightDown(tester, const Offset(700, 450));
    expect(activeTool(tester), core.Tool.select, reason: 'a right tap also shows the Select tool');
    await right.up();
    await tester.pump();
    expect(core.selectionCount(), 1, reason: 'the tap picked the line');
    expect(activeTool(tester), core.Tool.select, reason: 'the Select tool stays with the selection');

    final empty = await rightDown(tester, const Offset(1100, 200));
    await empty.up();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(core.selectionCount(), 0, reason: 'a tap on empty canvas selects nothing');
    expect(activeTool(tester), core.Tool.draw, reason: 'deselecting brings the interrupted pen back');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('a right press during a live stroke is swallowed and the stroke survives', (tester) => onLinux(() async {
    await open(tester);
    final pen = await leftDown(tester, const Offset(600, 450));
    await move(tester, pen, const Offset(700, 450));
    final right = await rightDown(tester, const Offset(750, 430));
    await right.up();
    await tester.pump();
    expect(core.selectionCount(), 0, reason: 'no one-off select during a live stroke');
    expect(activeTool(tester), core.Tool.draw, reason: 'a swallowed right press switches nothing');
    await move(tester, pen, const Offset(800, 450));
    await pen.up();
    await tester.pump();
    expect(committedRuns(), isNotEmpty, reason: 'the interrupted stroke still committed');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('the right gesture follows the saved lasso mode', (tester) => onLinux(() async {
    await open(tester, const DeviceSettings(
      penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}, selectMode: core.SelectMode.lasso));
    final pen = await leftDown(tester, const Offset(600, 450));
    await move(tester, pen, const Offset(700, 450));
    await move(tester, pen, const Offset(800, 450));
    await pen.up();
    await tester.pump();

    final right = await rightDown(tester, const Offset(580, 400));
    await move(tester, right, const Offset(840, 410));
    await move(tester, right, const Offset(830, 500));
    await move(tester, right, const Offset(590, 490));
    await move(tester, right, const Offset(581, 401));
    await right.up();
    await tester.pump();
    expect(core.selectionCount(), 1, reason: 'the lasso loop caught the line');
    expect(activeTool(tester), core.Tool.select, reason: 'the Select tool stays with the selection');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump();
    expect(activeTool(tester), core.Tool.draw);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('with the Select tool active, right-click keeps its usual behavior', (tester) => onLinux(() async {
    await open(tester);
    final pen = await leftDown(tester, const Offset(600, 450));
    await move(tester, pen, const Offset(700, 450));
    await move(tester, pen, const Offset(800, 450));
    await pen.up();
    await tester.pump();
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();

    final right = await rightDown(tester, const Offset(580, 420));
    await move(tester, right, const Offset(820, 420));
    await move(tester, right, const Offset(820, 480));
    await right.up();
    await tester.pump();
    expect(core.selectionCount(), 1, reason: 'right-click selects with the Select tool as before');
    expect(activeTool(tester), core.Tool.select);
    await tester.pumpWidget(const SizedBox.shrink());
  }));
}
