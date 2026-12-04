import 'dart:math' as math;

enum InputKind { down, move, up, cancel, wheel, finish }
enum InputDevice { touch, pen, mouse }

class InputSample {
  const InputSample({required this.id, required this.kind, this.pointer = 0,
    this.device = InputDevice.touch, this.x = 0, this.y = 0,
    this.pressure, this.timeUs = 0, this.middleButton = false, this.scrollDy = 0});

  final int id;
  final InputKind kind;
  final int pointer;
  final InputDevice device;
  final double x;
  final double y;
  final double? pressure;
  final int timeUs;
  final bool middleButton;
  final double scrollDy;
}

/// Only pens vary stroke width; fingers and mice draw at constant width.
double? penPressure(InputDevice device, double pressure, double min, double max) =>
    device == InputDevice.pen && max > min ? pressure : null;

class InputQueue {
  List<InputSample> _pending = [];

  void add(InputSample sample) => _pending.add(sample);

  List<InputSample> takeCutoff() {
    final samples = _pending;
    _pending = [];
    return samples;
  }
}

abstract class InputSink {
  void down(InputSample sample);
  void move(InputSample sample);
  void up(InputSample sample);
  void finish();
  void cancel();
  void pan(double dx, double dy);
  void zoom(double x, double y, double factor);
}

class CanvasInput {
  CanvasInput(this.sink);

  final InputSink sink;
  final Map<int, InputSample> _touches = {};
  InputSample? _drawing;
  InputSample? _panning;
  bool _touchGesture = false;
  bool _penMode = false;

  String gestureFor(InputSample sample) {
    if (sample.kind == InputKind.wheel || _touchGesture ||
        (sample.device == InputDevice.touch && sample.kind == InputKind.down &&
         _touches.isNotEmpty)) { return 'zoom'; }
    if ((_penMode && sample.device == InputDevice.touch) ||
        sample.middleButton || _panning?.pointer == sample.pointer) {
      return 'pan';
    }
    return 'draw';
  }

  void consume(InputSample sample) {
    if (sample.kind == InputKind.finish) {
      sink.finish();
      _drawing = null;
      _panning = null;
      _touches.clear();
      _touchGesture = false;
      return;
    }
    if (sample.kind == InputKind.wheel) {
      sink.zoom(sample.x, sample.y, math.exp(-sample.scrollDy / 200));
      return;
    }
    if (sample.device == InputDevice.pen && sample.kind == InputKind.down) {
      _penMode = true;
      _touchGesture = false;
      if (_drawing?.device == InputDevice.touch) {
        sink.cancel();
        _drawing = null;
      }
      _panning = null;
    }
    if (sample.device == InputDevice.touch) {
      _touch(sample);
    }
    switch (sample.kind) {
      case InputKind.down:
        if (_drawing != null || _panning != null || _touchGesture) {
          return;
        }
        if (sample.middleButton || (_penMode && sample.device == InputDevice.touch)) {
          _panning = sample;
        } else {
          _drawing = sample;
          sink.down(sample);
        }
      case InputKind.move:
        if (_panning?.pointer == sample.pointer) {
          sink.pan(sample.x - _panning!.x, sample.y - _panning!.y);
          _panning = sample;
        } else if (_drawing?.pointer == sample.pointer) {
          _drawing = sample;
          sink.move(sample);
        }
      case InputKind.up:
      case InputKind.cancel:
        if (_drawing?.pointer == sample.pointer) {
          if (sample.kind == InputKind.up) {
            sink.move(sample);
          }
          sink.up(sample);
          _drawing = null;
        }
        if (_panning?.pointer == sample.pointer) {
          _panning = null;
        }
      case InputKind.wheel:
      case InputKind.finish:
        break;
    }
  }

  void _touch(InputSample sample) {
    if (sample.kind == InputKind.down) {
      _touches[sample.pointer] = sample;
      if (_touches.length == 2 &&
          (_drawing == null || _drawing!.device == InputDevice.touch)) {
        if (_drawing != null) sink.cancel();
        _drawing = null;
        _panning = null;
        _touchGesture = true;
      }
    } else if (sample.kind == InputKind.move && _touches.containsKey(sample.pointer)) {
      final before = _touches.values.take(2).toList();
      _touches[sample.pointer] = sample;
      if (_touchGesture && before.length == 2) {
        final after = _touches.values.take(2).toList();
        final oldX = (before[0].x + before[1].x) / 2;
        final oldY = (before[0].y + before[1].y) / 2;
        final newX = (after[0].x + after[1].x) / 2;
        final newY = (after[0].y + after[1].y) / 2;
        sink.pan(newX - oldX, newY - oldY);
        final oldDistance = _distance(before[0], before[1]);
        final newDistance = _distance(after[0], after[1]);
        if (oldDistance > 0 && newDistance > 0) {
          sink.zoom(newX, newY, newDistance / oldDistance);
        }
      }
    } else if (sample.kind == InputKind.up || sample.kind == InputKind.cancel) {
      _touches.remove(sample.pointer);
      if (_touches.isEmpty) {
        _touchGesture = false;
      }
    }
  }

  double _distance(InputSample a, InputSample b) =>
      math.sqrt(math.pow(a.x - b.x, 2) + math.pow(a.y - b.y, 2));
}
