import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/input.dart';

InputSample sample(int id, InputKind kind, {int pointer = 1,
    double x = 0, double y = 0, InputDevice device = InputDevice.touch,
    bool middle = false, double scroll = 0}) => InputSample(
  id: id, kind: kind, pointer: pointer, x: x, y: y, device: device,
  timeUs: id * 100, middleButton: middle, scrollDy: scroll);

class RecordingSink implements InputSink {
  final calls = <String>[];
  final samples = <InputSample>[];
  final pans = <List<double>>[];
  final zooms = <List<double>>[];

  @override
  void down(InputSample sample) { calls.add('down'); samples.add(sample); }
  @override
  void move(InputSample sample) { calls.add('move'); samples.add(sample); }
  @override
  void up(InputSample sample) { calls.add('up'); samples.add(sample); }
  @override
  void finish() => calls.add('finish');
  @override
  void cancel() => calls.add('cancel');
  @override
  void pan(double dx, double dy) { calls.add('pan'); pans.add([dx, dy]); }
  @override
  void zoom(double x, double y, double factor) {
    calls.add('zoom'); zooms.add([x, y, factor]);
  }
}

void main() {
  test('recorded gestures follow active pan and touch state', () {
    final input = CanvasInput(RecordingSink());
    final down = sample(0, InputKind.down, device: InputDevice.mouse, middle: true);
    expect(input.gestureFor(down), 'pan');
    input.consume(down);
    expect(input.gestureFor(sample(1, InputKind.move, device: InputDevice.mouse)), 'pan');
    input.consume(sample(2, InputKind.finish));
    input.consume(sample(3, InputKind.down));
    final second = sample(4, InputKind.down, pointer: 2, x: 10);
    expect(input.gestureFor(second), 'zoom');
    input.consume(second);
    expect(input.gestureFor(sample(5, InputKind.move)), 'zoom');
    input.consume(sample(6, InputKind.finish));
    expect(input.gestureFor(sample(7, InputKind.down)), 'draw');
  });
  test('cutoff keeps all IDs in delivery order, independent of OS timestamps', () {
    final queue = InputQueue();
    for (var i = 0; i < 1000; i++) {
      queue.add(InputSample(id: i, kind: InputKind.move, timeUs: 1000 - i));
    }
    final first = queue.takeCutoff();
    queue.add(sample(1000, InputKind.move));
    expect(first.map((s) => s.id), List.generate(1000, (i) => i));
    expect(queue.takeCutoff().map((s) => s.id), [1000]);
    expect(queue.takeCutoff(), isEmpty);
  });

  test('samples queued while consuming wait for the next cutoff', () {
    final queue = InputQueue()..add(sample(1, InputKind.down));
    final consumed = <int>[];
    for (final event in queue.takeCutoff()) {
      consumed.add(event.id);
      queue.add(sample(2, InputKind.move));
    }
    expect(consumed, [1]);
    expect(queue.takeCutoff().map((s) => s.id), [2]);
    expect(queue.takeCutoff(), isEmpty);
  });

  for (final device in InputDevice.values) {
    test('$device draws every move and the up endpoint in order', () {
      final sink = RecordingSink();
      final input = CanvasInput(sink);
      final events = [
        sample(1, InputKind.down, device: device),
        sample(2, InputKind.move, x: 5, device: device),
        sample(3, InputKind.move, x: 10, device: device),
        sample(4, InputKind.up, x: 12, device: device),
      ];
      events.forEach(input.consume);
      expect(sink.calls, ['down', 'move', 'move', 'move', 'up']);
      expect(sink.samples.take(4), events);
      expect(sink.samples[3].x, 12);
    });
  }

  test('only pens with a pressure range report pressure', () {
    expect(penPressure(InputDevice.pen, 0.7, 0, 1), 0.7);
    expect(penPressure(InputDevice.pen, 1, 1, 1), isNull);
    expect(penPressure(InputDevice.touch, 0.7, 0, 1), isNull);
    expect(penPressure(InputDevice.mouse, 0.7, 0, 1), isNull);
  });

  test('pressure and timestamps reach the sink unchanged', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    const down = InputSample(id: 6, kind: InputKind.down, pointer: 2,
      device: InputDevice.pen, pressure: 0.7, timeUs: 123);
    input.consume(down);
    expect(sink.samples.single, same(down));
  });

  test('second touch cancels drawing, then pans and pinches without new ink', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    input.consume(sample(1, InputKind.down));
    input.consume(sample(2, InputKind.down, pointer: 2, x: 10));
    input.consume(sample(3, InputKind.move, pointer: 2, x: 20));
    expect(sink.calls, ['down', 'cancel', 'pan', 'zoom']);
    expect(sink.pans.single, [5, 0]);
    expect(sink.zooms.single, [10, 0, 2]);
    input.consume(sample(4, InputKind.up, pointer: 2, x: 20));
    input.consume(sample(5, InputKind.move, x: 5));
    input.consume(sample(6, InputKind.up, x: 5));
    expect(sink.calls.where((s) => s == 'move'), isEmpty);
    input.consume(sample(7, InputKind.down, pointer: 3));
    expect(sink.calls.last, 'down');
  });

  test('after a pen down one finger pans and pen still draws', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink, fingerToPan: true);
    input.consume(sample(1, InputKind.down, device: InputDevice.pen));
    input.consume(sample(2, InputKind.up, device: InputDevice.pen));
    sink.calls.clear();
    const afterQuiet = 3000;
    input.consume(sample(afterQuiet + 1, InputKind.down, x: 2, y: 3));
    final move = sample(afterQuiet + 2, InputKind.move, x: 7, y: 9);
    expect(input.gestureFor(move), 'pan');
    input.consume(move);
    input.consume(sample(afterQuiet + 3, InputKind.up));
    expect(sink.calls, ['pan']);
    expect(sink.pans.single, [5, 6]);
    input.consume(sample(afterQuiet + 4, InputKind.down, device: InputDevice.pen));
    expect(sink.calls.last, 'down');
  });

  test('coincident touches never send a nonfinite zoom', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    input.consume(sample(1, InputKind.down));
    input.consume(sample(2, InputKind.down, pointer: 2));
    input.consume(sample(3, InputKind.move, pointer: 2, x: 10));
    expect(sink.zooms, isEmpty);
    expect(sink.pans.single, [5, 0]);
  });

  test('middle mouse pans and wheel zooms at the cursor', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    input.consume(sample(1, InputKind.down, device: InputDevice.mouse, middle: true));
    input.consume(sample(2, InputKind.move, device: InputDevice.mouse, x: 8, y: 3));
    input.consume(sample(3, InputKind.up, device: InputDevice.mouse));
    input.consume(sample(4, InputKind.wheel, device: InputDevice.mouse,
      x: 20, y: 30, scroll: -100));
    expect(sink.calls, ['pan', 'zoom']);
    expect(sink.pans.single, [8, 3]);
    expect(sink.zooms.single.take(2), [20, 30]);
    expect(sink.zooms.single.last, greaterThan(1));
  });

  test('two fingers on a touchpad pan and pinch, unless locked or in the middle of a stroke', () {
    final sink = RecordingSink();
    var ended = 0;
    final input = CanvasInput(sink, onPanEnd: () => ended++);
    const both = InputSample(id: 1, kind: InputKind.touchpad, device: InputDevice.mouse, x: 20, y: 30, panX: 4, panY: -9, scale: 1.5);
    const end = InputSample(id: 2, kind: InputKind.touchpadEnd, device: InputDevice.mouse);
    input.consume(both);
    input.consume(end);
    expect(sink.pans.single, [4, -9]);
    expect(sink.zooms.single, [20, 30, 1.5]);
    expect(ended, 1);
    input.lockZoom = true;
    expect(input.gestureFor(both), 'pan');
    input.consume(both);
    expect((sink.pans.length, sink.zooms.length), (2, 1));
    input
      ..lockPan = true
      ..lockZoom = false;
    expect(input.gestureFor(both), 'zoom');
    input.consume(both);
    expect((sink.pans.length, sink.zooms.length), (2, 2));
    input.lockPan = false;
    input.consume(sample(3, InputKind.down, device: InputDevice.pen));
    expect(input.gestureFor(both), 'ignored');
    input.consume(both);
    expect((sink.pans.length, sink.zooms.length), (2, 2));
  });

  test('background cutoff drains real samples before finish, then ignores stale moves', () {
    final queue = InputQueue();
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    queue.add(sample(1, InputKind.down));
    queue.add(sample(2, InputKind.move, x: 10));
    queue.add(sample(3, InputKind.finish));
    queue.takeCutoff().forEach(input.consume);
    expect(sink.calls, ['down', 'move', 'finish']);
    expect(sink.samples.last.x, 10);
    input.consume(sample(4, InputKind.move, x: 20));
    input.consume(sample(5, InputKind.up, x: 20));
    expect(sink.calls, ['down', 'move', 'finish']);
    input.consume(sample(6, InputKind.down, pointer: 2));
    expect(sink.calls.last, 'down');
  });

  test('cancel finishes without adding a synthetic endpoint', () {
    final sink = RecordingSink();
    final input = CanvasInput(sink);
    input.consume(sample(1, InputKind.down));
    input.consume(sample(2, InputKind.cancel, x: 100));
    expect(sink.calls, ['down', 'up']);
  });
}
