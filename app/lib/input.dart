import 'dart:math' as math;

enum InputKind { down, move, up, cancel, wheel, touchpad, touchpadEnd, finish }
enum PenHoldAction { erase, discard }
enum InputDevice { touch, pen, mouse }

class InputSample {
  const InputSample({required this.id, required this.kind, this.pointer = 0,
    this.device = InputDevice.touch, this.x = 0, this.y = 0,
    this.pressure, this.holdAction, this.timeUs = 0, this.middleButton = false, this.handPan = false,
    this.scrollDy = 0, this.panX = 0, this.panY = 0, this.scale = 1});

  final int id;
  final InputKind kind;
  final PenHoldAction? holdAction;
  final int pointer;
  final InputDevice device;
  final double x;
  final double y;
  final double? pressure;
  final int timeUs;
  final bool middleButton;
  final bool handPan;
  final double scrollDy;
  final double panX;
  final double panY;
  final double scale;
}

double? penPressure(InputDevice device, double pressure, double min, double max) =>
    device == InputDevice.pen && max > min ? pressure : null;

class InputQueue {
  List<InputSample> _pending = [];

  void add(InputSample sample) => _pending.add(sample);

  Iterable<InputSample> get pending => _pending;

  List<InputSample> takeCutoff() {
    final samples = _pending;
    _pending = [];
    return samples;
  }
}

class DevicePixelPan {
  double _restX = 0;
  double _restY = 0;
  double _ratio = 0;
  Object? _camera;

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
    this.fingerToPan = false,
    this.claimsTouch,
    this.lockZoom = false,
    this.lockPan = false,
    this.penQuietTime = defaultPenQuietTime,
    this.onFirstPenLift,
    this.onPanEnd,
    this.onPanCancel,
    this.onPinch,
    bool notifyFirstPen = true,
  }) : _notifiedFirstPen = !notifyFirstPen;

  final void Function(double oldDistance, double newDistance)? onPinch;

  bool get touching => _touches.isNotEmpty;

  static const Duration defaultPenQuietTime = Duration(milliseconds: 250);

  final InputSink sink;
  bool palmRejection;
  bool fingerToPan;
  final bool Function(InputSample sample)? claimsTouch;
  bool lockZoom;
  bool lockPan;
  final Duration penQuietTime;
  final void Function()? onFirstPenLift;
  final void Function()? onPanEnd;
  final void Function()? onPanCancel;

  final Map<int, InputSample> _touches = {};
  InputSample? _drawing;
  bool get drawing => _drawing != null;
  int? get drawingPointer => _drawing?.pointer;
  InputSample? _panning;
  bool _handPan = false;
  bool get handPanning => _panning != null && _handPan;
  bool _touchGesture = false;
  bool _panActive = false;
  bool _touchPanCancelled = false;
  final _pens = <int>{};
  bool get _penDown => _pens.isNotEmpty;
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

  bool _isTouchSuppressed(InputSample sample) {
    if (!palmRejection) return false;
    if (_penDown) return true;
    final lastUp = _lastPenUpUs;
    return lastUp != null &&
        sample.timeUs >= lastUp &&
        (sample.timeUs - lastUp) < penQuietTime.inMicroseconds;
  }

  bool acceptsOffCanvas(InputSample sample) =>
      sample.device != InputDevice.touch || !_isTouchSuppressed(sample);

  bool _wantsPan(InputSample sample) =>
      sample.handPan ||
      sample.middleButton ||
      fingerToPan &&
          sample.device == InputDevice.touch &&
          _drawing?.pointer != sample.pointer &&
          claimsTouch?.call(sample) != true;

  String gestureFor(InputSample sample) {
    if (sample.kind == InputKind.wheel) return lockZoom ? 'ignored' : 'zoom';
    if (sample.kind == InputKind.touchpad || sample.kind == InputKind.touchpadEnd) {
      if (_drawing != null) return 'ignored';
      if (sample.scale != 1 && !lockZoom) return 'zoom';
      return lockPan ? 'ignored' : 'pan';
    }
    if (sample.device == InputDevice.touch && _isTouchSuppressed(sample)) {
      return 'ignored';
    }
    if (_touchGesture ||
        (sample.device == InputDevice.touch && sample.kind == InputKind.down &&
         _touches.isNotEmpty)) {
      return (lockZoom && lockPan) ? 'ignored' : 'zoom';
    }
    if (sample.device == InputDevice.pen && _panning?.device == InputDevice.pen &&
        _panning!.pointer != sample.pointer) {
      return 'ignored';
    }
    if (_wantsPan(sample) || _panning?.pointer == sample.pointer) {
      return lockPan ? 'ignored' : 'pan';
    }
    if (sample.device == InputDevice.pen) {
      if (sample.kind == InputKind.down) {
        if (_drawing != null && _drawing!.device != InputDevice.touch) return 'ignored';
      } else if (!ownsPen(sample.pointer)) {
        return 'ignored';
      }
    }
    return _penDown && sample.device == InputDevice.touch ? 'ignored' : 'draw';
  }

  bool ownsPen(int pointer) => _drawing?.pointer == pointer && _drawing?.device == InputDevice.pen;

  void endPen(int pointer, {required bool finish}) {
    if (!ownsPen(pointer)) return;
    if (finish) {
      sink.finish();
    } else {
      sink.cancel();
    }
    _drawing = null;
  }

  void cancel({bool keepPenContact = false}) {
    sink.cancel();
    _clearGesture();
    if (!keepPenContact) _pens.clear();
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
      _pens.clear();
      return;
    }
    if (sample.kind == InputKind.wheel) {
      if (!lockZoom) {
        sink.zoom(sample.x, sample.y, math.exp(-sample.scrollDy / 200));
      }
      return;
    }
    if (sample.kind == InputKind.touchpad) {
      if (_drawing != null) return;
      if (!lockPan && (sample.panX != 0 || sample.panY != 0)) {
        sink.pan(sample.panX, sample.panY);
        _panActive = true;
      }
      if (!lockZoom && sample.scale != 1) sink.zoom(sample.x, sample.y, sample.scale);
      return;
    }
    if (sample.kind == InputKind.touchpadEnd) {
      _finishPan(cancelled: false);
      return;
    }
    if (sample.device == InputDevice.pen) {
      if (sample.kind == InputKind.down) {
        _pens.add(sample.pointer);
        if (_panning?.device == InputDevice.pen) return;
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
        _pens.remove(sample.pointer);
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
        if (_wantsPan(sample)) {
          if (!lockPan && _panning == null && (_drawing == null || !palmRejection && _drawing!.device == InputDevice.pen)) {
            _panning = sample;
            _handPan = sample.handPan;
            _panActive = false;
          }
          return;
        }
        if (_drawing != null || _panning != null || _penDown && sample.device == InputDevice.touch) {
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
          if (sample.holdAction == PenHoldAction.discard) {
            sink.cancel();
          } else {
            if (sample.kind == InputKind.up) sink.move(sample);
            sink.up(sample);
          }
          _drawing = null;
        }
        if (_panning?.pointer == sample.pointer) {
          _panning = null;
          _finishPan(cancelled: sample.kind == InputKind.cancel);
        }
      case InputKind.wheel:
      case InputKind.touchpad:
      case InputKind.touchpadEnd:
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
