import 'dart:math' as math;

enum InputKind { down, move, up, cancel, wheel, finish }
enum InputDevice { touch, pen, mouse }

class InputSample {
  const InputSample({required this.id, required this.kind, this.pointer = 0,
    this.device = InputDevice.touch, this.x = 0, this.y = 0,
    this.pressure, this.timeUs = 0, this.middleButton = false, this.handPan = false,
    this.scrollDy = 0});

  final int id;
  final InputKind kind;
  final int pointer;
  final InputDevice device;
  final double x;
  final double y;
  final double? pressure;
  final int timeUs;
  final bool middleButton;
  final bool handPan;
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

/// Splits pan steps into whole device pixels and carries the rest to the next step, so ink
/// keeps the subpixel position it was rasterized at and the GPU can reuse that work. The rest
/// is dropped when the pixel ratio changes or when [camera] shows something else moved the view.
class DevicePixelPan {
  double _restX = 0;
  double _restY = 0;
  double _ratio = 0;
  Object? _camera;

  /// The part of a ([dx], [dy]) logical pixel step to apply now, in logical pixels.
  (double, double) take(double dx, double dy, double pixelRatio, {Object? camera}) {
    if (pixelRatio != _ratio || camera != _camera) {
      _restX = 0;
      _restY = 0;
      _ratio = pixelRatio;
    }
    final x = _restX + dx * pixelRatio;
    final y = _restY + dy * pixelRatio;
    final stepX = (x + 0.5).floorToDouble();
    final stepY = (y + 0.5).floorToDouble();
    _restX = x - stepX;
    _restY = y - stepY;
    return (stepX / pixelRatio, stepY / pixelRatio);
  }

  /// Records the camera as this pan left it.
  void moved(Object? camera) => _camera = camera;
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
  CanvasInput(
    this.sink, {
    this.palmRejection = true,
    this.fingerToPan = true,
    this.lockZoom = false,
    this.lockPan = false,
    this._penDetected = false,
    this.penQuietTime = defaultPenQuietTime,
    this.onFirstPenLift,
    this.onPanEnd,
    this.onPanCancel,
    this.onPinch,
    bool notifyFirstPen = true,
  }) : _notifiedFirstPen = !notifyFirstPen;

  /// Called on every two-finger step with the finger distance before and after, in logical px.
  final void Function(double oldDistance, double newDistance)? onPinch;

  /// Whether any finger is on the screen.
  bool get touching => _touches.isNotEmpty;

  /// Touch stays suppressed this long after a pen lifts when Palm rejection is on.
  static const Duration defaultPenQuietTime = Duration(milliseconds: 250);

  final InputSink sink;
  bool palmRejection;
  bool fingerToPan;
  bool lockZoom;
  bool lockPan;
  final Duration penQuietTime;
  final void Function()? onFirstPenLift;
  final void Function()? onPanEnd;
  final void Function()? onPanCancel;

  final Map<int, InputSample> _touches = {};
  InputSample? _drawing;
  InputSample? _panning;
  bool _handPan = false;
  bool get handPanning => _panning != null && _handPan;
  bool _touchGesture = false;
  bool _panActive = false;
  bool _touchPanCancelled = false;
  bool _penDetected;
  bool _penDown = false;
  int? _lastPenUpUs;
  bool _notifiedFirstPen;

  void _finishPan({required bool cancelled}) {
    if (!_panActive) return;
    _panActive = false;
    if (cancelled) {
      onPanCancel?.call();
    } else {
      onPanEnd?.call();
    }
  }

  bool get penDetected => _penDetected;

  bool _isTouchSuppressed(InputSample sample) {
    if (!palmRejection) return false;
    if (_penDown) return true;
    final lastUp = _lastPenUpUs;
    return lastUp != null &&
        sample.timeUs >= lastUp &&
        (sample.timeUs - lastUp) < penQuietTime.inMicroseconds;
  }

  /// Whether a press on a floating embed may act. A touch is ignored there exactly when the canvas
  /// would ignore it for palm rejection; a pen press counts as pen contact, as on the canvas.
  bool acceptsOffCanvas(InputSample sample) {
    if (sample.device == InputDevice.pen) {
      _penDetected = true;
      return true;
    }
    return sample.device != InputDevice.touch ||
        !_isTouchSuppressed(sample) && !(_penDetected && palmRejection && !fingerToPan);
  }

  String gestureFor(InputSample sample) {
    if (sample.kind == InputKind.wheel) return lockZoom ? 'ignored' : 'zoom';
    if (sample.device == InputDevice.touch && _isTouchSuppressed(sample)) {
      return 'ignored';
    }
    if (_touchGesture ||
        (sample.device == InputDevice.touch && sample.kind == InputKind.down &&
         _touches.isNotEmpty)) {
      return (lockZoom && lockPan) ? 'ignored' : 'zoom';
    }
    if (sample.handPan || _panning?.pointer == sample.pointer) {
      return lockPan ? 'ignored' : 'pan';
    }
    if (_penDetected && sample.device == InputDevice.touch) {
      if (fingerToPan) {
        return lockPan ? 'ignored' : 'pan';
      }
      if (palmRejection) return 'ignored';
      return 'draw';
    }
    if (sample.middleButton) {
      return lockPan ? 'ignored' : 'pan';
    }
    return 'draw';
  }

  void cancel() {
    sink.cancel();
    _clearGesture();
    _penDown = false;
  }

  void finishGesture() {
    sink.finish();
    _clearGesture();
  }

  void _clearGesture() {
    _drawing = null;
    _panning = null;
    _touches.clear();
    _touchGesture = false;
    _touchPanCancelled = false;
    _finishPan(cancelled: true);
  }

  void consume(InputSample sample) {
    if (sample.kind == InputKind.finish) {
      finishGesture();
      _penDown = false;
      return;
    }
    if (sample.kind == InputKind.wheel) {
      if (!lockZoom) {
        sink.zoom(sample.x, sample.y, math.exp(-sample.scrollDy / 200));
      }
      return;
    }
    if (sample.device == InputDevice.pen) {
      if (sample.kind == InputKind.down) {
        _penDetected = true;
        _penDown = true;
        _touchGesture = false;
        _touchPanCancelled = false;
        _touches.clear();
        if (_drawing?.device == InputDevice.touch) {
          sink.cancel();
          _drawing = null;
        }
        _panning = null;
        _finishPan(cancelled: true);
      } else if (sample.kind == InputKind.up || sample.kind == InputKind.cancel) {
        _penDown = false;
        _lastPenUpUs = sample.timeUs;
        if (!_notifiedFirstPen) {
          _notifiedFirstPen = true;
          onFirstPenLift?.call();
        }
      }
    }
    if (sample.device == InputDevice.touch) {
      if (_isTouchSuppressed(sample)) {
        if (sample.kind == InputKind.up || sample.kind == InputKind.cancel) {
          _touches.remove(sample.pointer);
          if (_panning?.pointer == sample.pointer) {
            _panning = null;
            _finishPan(cancelled: true);
          }
          if (_touches.length < 2) {
            _touchGesture = false;
            _touchPanCancelled = false;
            _finishPan(cancelled: true);
          }
        }
        return;
      }
      _touch(sample);
    }

    switch (sample.kind) {
      case InputKind.down:
        if (_touchGesture) return;
        if (sample.handPan || sample.middleButton ||
            (_penDetected && fingerToPan && sample.device == InputDevice.touch)) {
          if (!lockPan && _panning == null && (_drawing == null || !palmRejection && _drawing!.device == InputDevice.pen)) {
            _panning = sample;
            _handPan = sample.handPan;
            _panActive = false;
          }
          return;
        }
        if (_penDetected && palmRejection && !fingerToPan && sample.device == InputDevice.touch) {
          return;
        }
        if (_drawing != null || _panning != null) {
          return;
        }
        _drawing = sample;
        sink.down(sample);
      case InputKind.move:
        if (_panning?.pointer == sample.pointer) {
          if (!lockPan) {
            sink.pan(sample.x - _panning!.x, sample.y - _panning!.y);
            _panActive = !_handPan;
          }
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
          _finishPan(cancelled: sample.kind == InputKind.cancel);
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
        _touchPanCancelled = false;
        _panActive = false;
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
        if (!lockPan) {
          sink.pan(newX - oldX, newY - oldY);
          _panActive = true;
        }
        final oldDistance = _distance(before[0], before[1]);
        final newDistance = _distance(after[0], after[1]);
        if (!lockZoom && oldDistance > 0 && newDistance > 0) {
          onPinch?.call(oldDistance, newDistance);
          sink.zoom(newX, newY, newDistance / oldDistance);
        }
      }
    } else if (sample.kind == InputKind.up || sample.kind == InputKind.cancel) {
      if (_touchGesture && sample.kind == InputKind.cancel) {
        _touchPanCancelled = true;
      }
      _touches.remove(sample.pointer);
      if (_touches.isEmpty) {
        _touchGesture = false;
        final cancelled = _touchPanCancelled;
        _touchPanCancelled = false;
        _finishPan(cancelled: cancelled);
      }
    }
  }

  double _distance(InputSample a, InputSample b) =>
      math.sqrt(math.pow(a.x - b.x, 2) + math.pow(a.y - b.y, 2));
}
