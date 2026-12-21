import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'canvas/app/canvas_controller.dart';
import 'canvas/render/frame_presenter.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'records.dart';
import 'src/rust/api.dart' show FrameOut, ScreenPoint;

/// The input one frame takes: the queued samples, what gesture each started as, and its timings.
typedef FrameInput = ({List<InputSample> samples, Map<int, String> gestures, int cutoffUs, int vsyncUs,
    int intervalUs, int inputUs});

/// The canvas's input and frame path. Pointer events queue up as they arrive; each frame takes the
/// queue, applies it through [CanvasInput], gets the frame from the engine and records it through
/// the presenter, noting timings in [RunRecords]. Quiet mode fades the chrome while a stroke draws.
class CanvasFeed {
  CanvasFeed({
    required this.controller,
    required this.input,
    required this.records,
    required this.ink,
    required this.presenter,
    required this.frameOf,
    required this.onStrokeStart,
  });

  final CanvasController controller;
  final CanvasInput input;
  final RunRecords records;
  final InkLayer ink;
  final FramePresenter presenter;

  /// The engine's frame for a canvas area of that size.
  final FrameOut Function(double width, double height, int intervalUs) frameOf;

  /// A stroke started drawing.
  final VoidCallback onStrokeStart;

  final _queue = InputQueue();
  int _nextId = 0;
  final _finishedCutoffs = <int>[];
  bool _firstStroke = true;

  /// The pen or finger drawing the session's first stroke, until it lifts.
  int? firstStrokePointer;

  /// Quiet mode: chrome fades 150 ms into a stroke and returns when the pen lifts.
  final quiet = ValueNotifier<bool>(false);
  Timer? _quietTimer;
  int? _quietPointer;

  /// The last frame as the presenter recorded it, and its size.
  ui.Picture? recording;

  ui.Picture? recordingAbove;
  FrameOut? lastFrame;
  FrameOut? visibleFrame;
  Size? viewport;
  double pixelRatio = 1;
  double? _recordingRatio;
  Size? _recordingSize;
  BigInt? _presentationEpoch;
  bool _onDevicePixel = false;
  bool get onDevicePixel => _onDevicePixel;
  Duration? _previousTick;
  int _tickIntervalUs = 0;
  final _coreWatch = Stopwatch();
  final _drawWatch = Stopwatch();

  /// Notes a tick of the screen's ticker, for the frame interval when the display has no refresh rate.
  void tick(Duration elapsed) {
    final previous = _previousTick;
    if (previous != null) _tickIntervalUs = (elapsed - previous).inMicroseconds;
    _previousTick = elapsed;
  }

  /// The app went to the background: ticks restart, and while it is away no stroke stays live.
  void pause({required bool away}) {
    _previousTick = null;
    if (!away) return;
    ink.clear();
    _finishedCutoffs.clear();
    firstStrokePointer = null;
  }

  /// Queues [event], which arrived at [arrivalUs], for the next frame. The [hand] pans with it.
  void enqueue(PointerEvent event, InputKind kind, int arrivalUs,
      {required double refreshHz, required bool prediction, required bool hand}) {
    final device = inputDeviceOf(event.kind);
    final id = _nextId++;
    final middleButton = device == InputDevice.mouse && event.buttons & kMiddleMouseButton != 0;
    records.input(common: records.metadata(refreshHz: refreshHz, prediction: prediction, inkLayer: ink.enabled),
      id: id, inputType: switch (device) {
        InputDevice.touch => 'finger', InputDevice.pen => 'pen',
        InputDevice.mouse => 'mouse',
      }, arrivalUs: arrivalUs, osEventUs: event.timeStamp.inMicroseconds,
      phase: kind.name, pointer: event.pointer,
      x: event.localPosition.dx, y: event.localPosition.dy);
    _queue.add(InputSample(
      id: id, kind: kind, pointer: event.pointer, device: device,
      x: event.localPosition.dx, y: event.localPosition.dy,
      pressure: penPressure(device, event.pressure, event.pressureMin, event.pressureMax),
      timeUs: event.timeStamp.inMicroseconds,
      middleButton: middleButton,
      handPan: hand && !middleButton,
      scrollDy: event is PointerScrollEvent ? event.scrollDelta.dy : 0,
    ));
  }

  /// Clears the native ink once the frame that finished its stroke is built.
  void inkTimings(List<ui.FrameTiming> timings) {
    for (final timing in timings) {
      final start = timing.timestampInMicroseconds(ui.FramePhase.buildStart);
      final end = timing.timestampInMicroseconds(ui.FramePhase.buildFinish);
      final finished = _finishedCutoffs.any((cutoff) => start <= cutoff && cutoff <= end);
      _finishedCutoffs.removeWhere((cutoff) => start <= cutoff && cutoff <= end);
      if (finished) ink.clear();
    }
  }

  /// Ends any live gesture and applies the queued edits now, instead of at the next frame. Drained
  /// input counts as an edit, so a following flush saves it.
  void drain({bool keepPenContact = false}) {
    final samples = _queue.takeCutoff();
    for (final sample in samples) {
      input.consume(sample);
    }
    if (keepPenContact) {
      input.finishGesture();
    } else {
      input.consume(InputSample(id: _nextId++, kind: InputKind.finish));
    }
    if (samples.isNotEmpty) controller.edited();
  }

  /// Drops queued input and the stroke in progress, as if every pointer had lifted.
  void cancel() {
    _queue.takeCutoff();
    input.cancel();
    endQuiet();
  }

  void endQuiet() {
    _quietTimer?.cancel();
    _quietPointer = null;
    quiet.value = false;
  }

  void _trackQuiet(List<InputSample> samples, Map<int, String> gestures) {
    for (final sample in samples) {
      if (sample.kind == InputKind.down && gestures[sample.id] == 'draw' && _quietPointer == null) {
        onStrokeStart();
        _quietPointer = sample.pointer;
        _quietTimer?.cancel();
        _quietTimer = Timer(const Duration(milliseconds: 150), () {
          if (_quietPointer != null) quiet.value = true;
        });
      } else if ((sample.kind == InputKind.up || sample.kind == InputKind.cancel ||
          sample.kind == InputKind.finish) && sample.pointer == _quietPointer) {
        endQuiet();
      }
    }
  }

  /// Takes the input queued until now and applies it. On a new [size] the presenter first gets a
  /// frame of that size. [refreshRate] is the display's, 0 when unknown.
  FrameInput takeInput(Size size, {required double refreshRate, required double pixelRatio}) {
    final cutoffUs = records.nowUs();
    final vsyncUs = SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds;
    final samples = _queue.takeCutoff();
    if (samples.isNotEmpty) controller.edited();
    if (ink.enabled && samples.any((sample) => sample.kind == InputKind.up || sample.kind == InputKind.cancel)) {
      _finishedCutoffs.add(cutoffUs);
    }
    final intervalUs = refreshRate > 0 ? (Duration.microsecondsPerSecond / refreshRate).round() : _tickIntervalUs;
    this.pixelRatio = pixelRatio;
    _coreWatch.reset();
    _drawWatch.reset();
    if (viewport != size) {
      final initial = core(() => frameOf(size.width, size.height, intervalUs));
      ingest(initial);
      viewport = size;
    }
    final inputWatch = Stopwatch()..start();
    final gestures = <int, String>{};
    for (final sample in samples) {
      if (sample.kind != InputKind.finish) gestures[sample.id] = input.gestureFor(sample);
      input.consume(sample);
    }
    inputWatch.stop();
    _trackQuiet(samples, gestures);
    return (samples: samples, gestures: gestures, cutoffUs: cutoffUs, vsyncUs: vsyncUs, intervalUs: intervalUs,
        inputUs: inputWatch.elapsedMicroseconds);
  }

  void ingest(FrameOut frame) {
    _drawWatch.start();
    try {
      presenter.update(frame);
    } finally {
      _drawWatch.stop();
    }
  }

  /// After this frame, notes whether the canvas at [key] starts on a whole device pixel of a window
  /// with [windowRatio], so frames can paint pixel-aligned.
  void alignTo(GlobalKey key, double windowRatio) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final box = key.currentContext?.findRenderObject();
      final origin = box is RenderBox && box.hasSize ? box.localToGlobal(Offset.zero) * windowRatio : null;
      _onDevicePixel = origin != null &&
          (origin - Offset(origin.dx.roundToDouble(), origin.dy.roundToDouble())).distanceSquared < 1e-6;
    });
  }

  /// Runs [run], counted as engine time in the frame's record.
  T core<T>(T Function() run) {
    _coreWatch.start();
    try {
      return run();
    } finally {
      _coreWatch.stop();
    }
  }

  /// Puts [frame] on screen: the presenter takes it, with [assets] for paper and cover images and
  /// [deskColor] around the pages, and records it into [recording].
  void present(FrameOut frame, Size size, {required Map<int, ui.Image> assets, required Color deskColor}) {
    _drawWatch.start();
    if (size != _recordingSize || pixelRatio != _recordingRatio ||
        frame.presentationEpoch != _presentationEpoch) {
      invalidatePresentation();
      _recordingSize = size;
      _recordingRatio = pixelRatio;
      _presentationEpoch = frame.presentationEpoch;
    }
    if (presenter case final ScreenStyle style) {
      style
        ..pixelRatio = pixelRatio
        ..assets = assets
        ..deskColor = deskColor;
    }
    presenter.viewport = size;
    presenter.update(frame);
    recording?.dispose();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (presenter case final ScreenFramePresenter screen) {
      screen.paintScreen(canvas, frame, pixelRatio: pixelRatio, deviceAligned: _onDevicePixel);
      visibleFrame = screen.screenFrame;
    } else {
      presenter.paint(canvas, frame, pixelRatio: _onDevicePixel ? pixelRatio : null);
      visibleFrame = frame;
    }
    recording = recorder.endRecording();
    recordingAbove?.dispose();
    recordingAbove = null;
    if (presenter case final LayeredPresenter layered when layered.leftAbove) {
      final above = ui.PictureRecorder();
      layered.paintAbove(ui.Canvas(above));
      recordingAbove = above.endRecording();
    }
    lastFrame = frame;
    _drawWatch.stop();
  }

  void invalidatePresentation() {
    if (presenter case final ScreenFramePresenter screen) screen.invalidateScreen();
    visibleFrame = null;
  }

  /// Notes [frame] and the [taken] input in the records, marking the session's first stroke.
  void record(FrameOut frame, FrameInput taken, {required double refreshHz, required bool prediction}) {
    final FrameInput(:samples, :gestures) = taken;
    for (final sample in samples) {
      if (_firstStroke && sample.kind == InputKind.down && gestures[sample.id] == 'draw') {
        _firstStroke = false;
        firstStrokePointer = sample.pointer;
      }
    }
    final firstStroke = firstStrokePointer != null;
    if (samples.any((s) => s.pointer == firstStrokePointer && (s.kind == InputKind.up || s.kind == InputKind.cancel)) ||
        samples.any((s) => s.device == InputDevice.touch && gestures[s.id] == 'zoom')) {
      firstStrokePointer = null;
    }
    final inkPath = presenter is InkPathReporter ? (presenter as InkPathReporter).lastInkPathName : null;
    records.frame(common: records.metadata(refreshHz: refreshHz, prediction: prediction, inkLayer: ink.enabled),
      vsyncUs: taken.vsyncUs, cutoffUs: taken.cutoffUs, inputs: gestures,
      inputUs: taken.inputUs, coreUs: _coreWatch.elapsedMicroseconds,
      drawUs: _drawWatch.elapsedMicroseconds,
      memoryBytes: records.recordFrameMemory ? residentBytes() : null,
      firstUse: firstStroke ? 'first_stroke' : null,
      inkPath: inkPath,
      activeTip: _xy(frame.activeTip), activeLast: _xy(frame.activeLast));
  }

  void dispose() {
    _quietTimer?.cancel();
    quiet.dispose();
    recording?.dispose();
    recordingAbove?.dispose();
  }
}

List<double>? _xy(ScreenPoint? point) => point == null ? null : [point.x, point.y];

InputDevice inputDeviceOf(PointerDeviceKind kind) => switch (kind) {
  PointerDeviceKind.touch => InputDevice.touch,
  PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => InputDevice.pen,
  _ => InputDevice.mouse,
};
