import 'package:canvelis/input.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Sink implements InputSink {
  final calls = <String>[];
  final pans = <List<double>>[];
  final zooms = <List<double>>[];

  @override
  void down(InputSample sample) => calls.add('${sample.device.name}:down');
  @override
  void move(InputSample sample) => calls.add('${sample.device.name}:move');
  @override
  void up(InputSample sample) => calls.add('${sample.device.name}:up');
  @override
  void finish() => calls.add('finish');
  @override
  void cancel() => calls.add('cancel');
  @override
  void pan(double dx, double dy) {
    calls.add('pan');
    pans.add([dx, dy]);
  }
  @override
  void zoom(double x, double y, double factor) {
    calls.add('zoom');
    zooms.add([x, y, factor]);
  }
}

InputSample _s(
  int id,
  InputKind kind, {
  int pointer = 1,
  InputDevice device = InputDevice.touch,
  double x = 0,
  double y = 0,
  int? timeUs,
  bool handPan = false,
}) => InputSample(
  id: id,
  kind: kind,
  pointer: pointer,
  device: device,
  x: x,
  y: y,
  timeUs: timeUs ?? id * 1000,
  handPan: handPan,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  for (final device in InputDevice.values) {
    test('Hand owns only the ${device.name} drag and skips navigation pan completion', () {
      final sink = _Sink();
      var panEnds = 0;
      final input = CanvasInput(sink, fingerToPan: false, onPanEnd: () => panEnds++);
      final down = _s(1, InputKind.down, device: device, handPan: true);
      expect(input.gestureFor(down), 'pan');
      input.consume(down);
      input.consume(_s(2, InputKind.move, device: device, pointer: 5, x: 30));
      input.consume(_s(3, InputKind.move, device: device, x: 20, y: -8));
      input.consume(_s(4, InputKind.up, device: device));
      expect(sink.calls, ['pan']);
      expect(sink.pans.single, [20, -8]);
      expect(input.handPanning, isFalse);
      expect(panEnds, 0);
    });
  }

  test('a locked Hand drag stays ignored, and a second finger can still pinch', () {
    final sink = _Sink();
    final input = CanvasInput(sink, lockPan: true);
    final down = _s(1, InputKind.down, handPan: true);
    expect(input.gestureFor(down), 'ignored');
    input.consume(down);
    input.lockPan = false;
    input.consume(_s(2, InputKind.move, x: 5));
    expect(sink.calls, isEmpty);
    input.lockPan = true;
    input.consume(_s(3, InputKind.down, pointer: 2, x: 20, handPan: true));
    input.consume(_s(4, InputKind.move, pointer: 2, x: 30));
    expect(sink.calls, ['zoom']);
  });

  test('tool switches finish Hand ownership and preserve palm rejection until the pen lifts', () {
    final sink = _Sink();
    final input = CanvasInput(sink, fingerToPan: false);
    input.consume(_s(1, InputKind.down, device: InputDevice.pen, handPan: true));
    input.consume(_s(2, InputKind.move, device: InputDevice.pen, x: 10));
    input.finishGesture();
    input.consume(_s(3, InputKind.move, device: InputDevice.pen, x: 20));
    final palm = _s(4, InputKind.down, pointer: 2, handPan: true);
    expect(input.gestureFor(palm), 'ignored');
    input.consume(palm);
    input.consume(_s(5, InputKind.up, device: InputDevice.pen));
    expect(input.gestureFor(_s(6, InputKind.down, handPan: true)), 'ignored');
    final finger = _s(7, InputKind.down, handPan: true, timeUs: 300000);
    expect(input.gestureFor(finger), 'pan');
    input.consume(finger);
    input.consume(_s(8, InputKind.cancel, timeUs: 301000));
    expect(input.handPanning, isFalse);
    expect(sink.calls, ['pan', 'finish']);
  });

  test('until a pen is detected, one finger draws and two fingers pinch/pan', () {
    final sink = _Sink();
    final input = CanvasInput(sink);
    expect(input.penDetected, isFalse);

    input.consume(_s(1, InputKind.down, x: 10, y: 10));
    input.consume(_s(2, InputKind.move, x: 20, y: 20));
    input.consume(_s(3, InputKind.up, x: 20, y: 20));
    expect(sink.calls, ['touch:down', 'touch:move', 'touch:move', 'touch:up']);

    sink.calls.clear();
    input.consume(_s(4, InputKind.down, pointer: 1, x: 0));
    input.consume(_s(5, InputKind.down, pointer: 2, x: 10));
    input.consume(_s(6, InputKind.move, pointer: 2, x: 20));
    expect(sink.calls, ['touch:down', 'cancel', 'pan', 'zoom']);
  });

  test('pen down cancels finger stroke, draws first stroke, and triggers callback on first lift', () {
    final sink = _Sink();
    var lifts = 0;
    final input = CanvasInput(sink, onFirstPenLift: () => lifts++);

    // Finger stroke in progress is cancelled when pen touches down.
    input.consume(_s(1, InputKind.down, pointer: 1, x: 5));
    input.consume(_s(2, InputKind.down, pointer: 2, device: InputDevice.pen, x: 30));
    expect(lifts, 0);
    input.consume(_s(3, InputKind.move, pointer: 2, device: InputDevice.pen, x: 50));
    expect(lifts, 0);
    input.consume(_s(4, InputKind.up, pointer: 2, device: InputDevice.pen, x: 50));
    expect(lifts, 1);
    expect(sink.calls, ['touch:down', 'cancel', 'pen:down', 'pen:move', 'pen:move', 'pen:up']);

    // Second pen stroke does not fire callback again.
    input.consume(_s(5, InputKind.down, pointer: 3, device: InputDevice.pen, x: 10));
    input.consume(_s(6, InputKind.up, pointer: 3, device: InputDevice.pen, x: 10));
    expect(lifts, 1);
  });

  test('Palm on and FingerToPan on: 1 finger pans, 2 pinch, touch while pen down & quiet time ignored', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: true, fingerToPan: true, penDetected: true);
    const tPenUp = 100_000;
    const afterQuiet = tPenUp + 300_000;

    // Touch while pen is down -> ignored.
    input.consume(_s(1, InputKind.down, pointer: 10, device: InputDevice.pen, timeUs: 10_000));
    input.consume(_s(2, InputKind.down, pointer: 1, timeUs: 12_000));
    input.consume(_s(3, InputKind.move, pointer: 1, x: 50, timeUs: 14_000));
    input.consume(_s(4, InputKind.up, pointer: 1, timeUs: 16_000));
    input.consume(_s(5, InputKind.up, pointer: 10, device: InputDevice.pen, timeUs: tPenUp));
    expect(sink.calls, ['pen:down', 'pen:move', 'pen:up']);

    // Touch within quiet window -> ignored.
    sink.calls.clear();
    input.consume(_s(6, InputKind.down, pointer: 2, timeUs: tPenUp + 10_000));
    input.consume(_s(7, InputKind.move, pointer: 2, x: 40, timeUs: tPenUp + 20_000));
    input.consume(_s(8, InputKind.up, pointer: 2, timeUs: tPenUp + 30_000));
    expect(sink.calls, isEmpty);

    // After quiet window: 1 finger pans, 2 fingers pinch/pan.
    input.consume(_s(9, InputKind.down, pointer: 3, x: 0, timeUs: afterQuiet));
    input.consume(_s(10, InputKind.move, pointer: 3, x: 15, y: -5, timeUs: afterQuiet + 1000));
    input.consume(_s(11, InputKind.up, pointer: 3, timeUs: afterQuiet + 2000));
    expect(sink.calls, ['pan']);
    expect(sink.pans.single, [15, -5]);

    sink.calls.clear();
    input.consume(_s(12, InputKind.down, pointer: 4, x: 0, timeUs: afterQuiet + 5000));
    input.consume(_s(13, InputKind.down, pointer: 5, x: 10, timeUs: afterQuiet + 6000));
    input.consume(_s(14, InputKind.move, pointer: 5, x: 20, timeUs: afterQuiet + 7000));
    expect(sink.calls, ['pan', 'zoom']);
  });

  test('Palm on and FingerToPan off: 1 finger ignored, 2 pinch, touch while pen down ignored', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: true, fingerToPan: false, penDetected: true);

    input.consume(_s(1, InputKind.down, pointer: 1, x: 10, timeUs: 1_000_000));
    input.consume(_s(2, InputKind.move, pointer: 1, x: 30, timeUs: 1_001_000));
    input.consume(_s(3, InputKind.up, pointer: 1, x: 30, timeUs: 1_002_000));
    expect(sink.calls, isEmpty);

    input.consume(_s(4, InputKind.down, pointer: 2, x: 0, timeUs: 1_010_000));
    input.consume(_s(5, InputKind.down, pointer: 3, x: 10, timeUs: 1_011_000));
    input.consume(_s(6, InputKind.move, pointer: 3, x: 20, timeUs: 1_012_000));
    expect(sink.calls, ['pan', 'zoom']);
  });

  test('Palm off and FingerToPan on: 1 finger pans even while pen down, 2 pinch', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: false, fingerToPan: true, penDetected: true);

    input.consume(_s(1, InputKind.down, pointer: 10, device: InputDevice.pen, x: 10));
    input.consume(_s(2, InputKind.down, pointer: 1, x: 0));
    input.consume(_s(3, InputKind.move, pointer: 1, x: 12, y: 4));
    input.consume(_s(4, InputKind.up, pointer: 1));
    input.consume(_s(5, InputKind.up, pointer: 10, device: InputDevice.pen));
    expect(sink.calls, ['pen:down', 'pan', 'pen:move', 'pen:up']);
    expect(sink.pans.single, [12, 4]);
  });

  test('Palm off and FingerToPan off: 1 finger draws, 2 pinch', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: false, fingerToPan: false, penDetected: true);

    input.consume(_s(1, InputKind.down, pointer: 1, x: 10));
    input.consume(_s(2, InputKind.move, pointer: 1, x: 25));
    input.consume(_s(3, InputKind.up, pointer: 1, x: 25));
    expect(sink.calls, ['touch:down', 'touch:move', 'touch:move', 'touch:up']);

    sink.calls.clear();
    input.consume(_s(4, InputKind.down, pointer: 2, x: 0));
    input.consume(_s(5, InputKind.down, pointer: 3, x: 10));
    input.consume(_s(6, InputKind.move, pointer: 3, x: 20));
    expect(sink.calls, ['touch:down', 'cancel', 'pan', 'zoom']);
  });

  testWidgets('middle-mouse drag highlights Hand while held and returns to the active tool on release', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(const MaterialApp(
      home: CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
      ),
    ));
    await tester.pump();

    CanvasDock dock() => tester.widget<CanvasDock>(find.byType(CanvasDock));
    expect(dock().selectedTool, core.Tool.draw);
    expect(dock().handSelected, isFalse);

    final startRev = core.navigationRevision();
    final middle = await tester.startGesture(
      const Offset(600, 450),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await tester.pump();
    await middle.moveBy(const Offset(40, 20));
    await tester.pump();
    expect(dock().handSelected, isTrue, reason: 'Hand highlights while middle-button panning');
    expect(dock().selectedTool, core.Tool.draw);
    expect(core.navigationRevision(), isNot(startRev));

    await middle.up();
    await tester.pump();
    expect(dock().handSelected, isFalse, reason: 'Pen returns cleanly on release');
    expect(dock().selectedTool, core.Tool.draw);
    expect(core.canUndo(), isFalse);

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(dock().selectedTool, core.Tool.highlight);

    final cancelled = await tester.startGesture(
      const Offset(600, 450),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await tester.pump();
    await cancelled.moveBy(const Offset(30, 10));
    await tester.pump();
    expect(dock().handSelected, isTrue);

    await cancelled.cancel();
    await tester.pump();
    expect(dock().handSelected, isFalse);
    expect(dock().selectedTool, core.Tool.highlight);
    expect(core.canUndo(), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
