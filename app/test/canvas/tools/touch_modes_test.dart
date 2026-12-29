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

  test('a second pen cannot take over a Hand drag', () {
    final sink = _Sink();
    final input = CanvasInput(sink);
    input.consume(_s(1, InputKind.down, device: InputDevice.pen, handPan: true));
    final other = _s(2, InputKind.down, pointer: 2, device: InputDevice.pen, handPan: true);
    input.consume(other);
    input.consume(_s(3, InputKind.move, pointer: 2, device: InputDevice.pen, x: 80));
    input.consume(_s(4, InputKind.cancel, pointer: 2, device: InputDevice.pen));
    input.consume(_s(5, InputKind.move, device: InputDevice.pen, x: 10));
    input.consume(_s(6, InputKind.up, device: InputDevice.pen));
    expect(sink.pans, [[10, 0]]);
    expect(input.handPanning, isFalse);
  });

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

  test('stylus clock lifting a second pen preserves palm rejection for the owner', () {
    final sink = _Sink();
    final input = CanvasInput(sink);
    input.consume(_s(1, InputKind.down, device: InputDevice.pen, pointer: 77));
    final other = _s(2, InputKind.down, device: InputDevice.pen, pointer: 42);
    expect(input.gestureFor(other), 'ignored');
    input.consume(other);
    input.consume(_s(3, InputKind.up, device: InputDevice.pen, pointer: 42));
    expect(input.acceptsOffCanvas(_s(4, InputKind.down, timeUs: 400000)), isFalse);
    input.consume(_s(5, InputKind.move, device: InputDevice.pen, pointer: 77));
    input.consume(_s(6, InputKind.up, device: InputDevice.pen, pointer: 77));
    expect(sink.calls, ['pen:down', 'pen:move', 'pen:move', 'pen:up']);
    expect(input.acceptsOffCanvas(_s(7, InputKind.down, timeUs: 400000)), isTrue);
  });

  test('tool switches finish Hand ownership and preserve palm rejection until the pen lifts', () {
    final sink = _Sink();
    final input = CanvasInput(sink, fingerToPan: false);
    input.consume(_s(1, InputKind.down, device: InputDevice.pen, handPan: true));
    input.consume(_s(2, InputKind.move, device: InputDevice.pen, x: 10));
    input.finishGesture();
    input.consume(_s(3, InputKind.move, device: InputDevice.pen, x: 20));
    final palm = _s(4, InputKind.down, pointer: 2, handPan: true);
    expect(input.acceptsOffCanvas(palm), isFalse);
    expect(input.gestureFor(palm), 'ignored');
    input.consume(palm);
    input.consume(_s(5, InputKind.up, device: InputDevice.pen));
    expect(input.acceptsOffCanvas(_s(6, InputKind.down)), isFalse);
    expect(input.gestureFor(_s(6, InputKind.down, handPan: true)), 'ignored');
    final finger = _s(7, InputKind.down, handPan: true, timeUs: 300000);
    expect(input.gestureFor(finger), 'pan');
    input.consume(finger);
    input.consume(_s(8, InputKind.cancel, timeUs: 301000));
    expect(input.handPanning, isFalse);
    expect(sink.calls, ['pan', 'finish']);
  });

  for (final pan in [false, true]) {
    for (final palm in [false, true]) {
      for (final pen in [false, true]) {
        test('one finger pan=$pan palm=$palm afterPen=$pen', () {
          final sink = _Sink();
          final input = CanvasInput(sink, fingerToPan: pan, palmRejection: palm);
          if (pen) {
            input.consume(_s(1, InputKind.down, device: InputDevice.pen));
            input.consume(_s(2, InputKind.up, device: InputDevice.pen));
            sink.calls.clear();
          }
          final down = _s(500, InputKind.down);
          input.consume(down);
          input.consume(_s(501, InputKind.move, x: 20));
          input.consume(_s(502, InputKind.up, x: 20));
          expect(sink.calls, pan ? ['pan'] : ['touch:down', 'touch:move', 'touch:move', 'touch:up']);
          expect(input.gestureFor(down), pan ? 'pan' : 'draw');
          expect(input.acceptsOffCanvas(down), isTrue);
          sink.calls.clear();
          input.consume(_s(503, InputKind.down, handPan: true));
          input.consume(_s(504, InputKind.move, x: 20));
          input.consume(_s(505, InputKind.up));
          expect(sink.calls, ['pan']);
          sink.calls.clear();
          input.consume(_s(506, InputKind.down));
          input.consume(_s(507, InputKind.down, pointer: 2, x: 10));
          input.consume(_s(508, InputKind.move, pointer: 2, x: 20));
          expect(sink.calls, [if (!pan) ...['touch:down', 'cancel'], 'pan', 'zoom']);
        });
      }
    }
  }

  test('by default, one finger draws and two fingers pinch/pan', () {
    final sink = _Sink();
    final input = CanvasInput(sink);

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

    input.consume(_s(1, InputKind.down, pointer: 1, x: 5));
    input.consume(_s(2, InputKind.down, pointer: 2, device: InputDevice.pen, x: 30));
    expect(lifts, 0);
    input.consume(_s(3, InputKind.move, pointer: 2, device: InputDevice.pen, x: 50));
    expect(lifts, 0);
    input.consume(_s(4, InputKind.up, pointer: 2, device: InputDevice.pen, x: 50));
    expect(lifts, 1);
    expect(sink.calls, ['touch:down', 'cancel', 'pen:down', 'pen:move', 'pen:move', 'pen:up']);

    input.consume(_s(5, InputKind.down, pointer: 3, device: InputDevice.pen, x: 10));
    input.consume(_s(6, InputKind.up, pointer: 3, device: InputDevice.pen, x: 10));
    expect(lifts, 1);
  });

  test('Palm on and FingerToPan on: 1 finger pans, 2 pinch, touch while pen down & quiet time ignored', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: true, fingerToPan: true);
    const tPenUp = 100_000;
    const afterQuiet = tPenUp + 300_000;

    input.consume(_s(1, InputKind.down, pointer: 10, device: InputDevice.pen, timeUs: 10_000));
    input.consume(_s(2, InputKind.down, pointer: 1, timeUs: 12_000));
    input.consume(_s(3, InputKind.move, pointer: 1, x: 50, timeUs: 14_000));
    input.consume(_s(4, InputKind.up, pointer: 1, timeUs: 16_000));
    input.consume(_s(5, InputKind.up, pointer: 10, device: InputDevice.pen, timeUs: tPenUp));
    expect(sink.calls, ['pen:down', 'pen:move', 'pen:up']);

    sink.calls.clear();
    input.consume(_s(6, InputKind.down, pointer: 2, timeUs: tPenUp + 10_000));
    input.consume(_s(7, InputKind.move, pointer: 2, x: 40, timeUs: tPenUp + 20_000));
    input.consume(_s(8, InputKind.up, pointer: 2, timeUs: tPenUp + 30_000));
    expect(sink.calls, isEmpty);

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

  test('Palm off and FingerToPan on: 1 finger pans even while pen down, 2 pinch', () {
    final sink = _Sink();
    final input = CanvasInput(sink, palmRejection: false, fingerToPan: true);

    input.consume(_s(1, InputKind.down, pointer: 10, device: InputDevice.pen, x: 10));
    input.consume(_s(2, InputKind.down, pointer: 1, x: 0));
    input.consume(_s(3, InputKind.move, pointer: 1, x: 12, y: 4));
    input.consume(_s(4, InputKind.up, pointer: 1));
    input.consume(_s(5, InputKind.up, pointer: 10, device: InputDevice.pen));
    expect(sink.calls, ['pen:down', 'pan', 'pen:move', 'pen:up']);
    expect(sink.pans.single, [12, 4]);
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
