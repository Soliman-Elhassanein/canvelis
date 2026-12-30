import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'canvas/app/canvas_controller.dart';
import 'canvas/render/frame_owner.dart';
import 'canvas/render/frame_presenter.dart';
import 'canvas/render/picture_memory.dart';
import 'canvas/render/same_frame.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'records.dart';
import 'live_performance.dart';
import 'performance.dart';
import 'src/rust/api.dart' show FrameOut, ScreenPoint, SpaceKind;

typedef FrameInput = ({List<InputSample> samples, Map<int, String> gestures, Map<int, int>? finished, int cutoffUs, int vsyncUs,
    int intervalUs, int inputUs});

class CanvasFeed {
  static void Function(int updateUs, int paintUs)? onReleaseRecording;

  CanvasFeed({
    required this.frames,
    required this.controller,
    required this.input,
    required this.records,
    required this.memory,
    required this.ink,
    required this.presenter,
    required this.frameOf,
    required this.onStrokeStart,
  });

  final FrameOwner frames;
  final CanvasController controller;
  final CanvasInput input;
  final RunRecords? records;
  final PictureMemory memory;
  final InkLayer ink;
  final FramePresenter presenter;

  final FrameOut Function(double width, double height, int intervalUs) frameOf;

  final VoidCallback onStrokeStart;

  LivePerformance? performance;
  final _queue = InputQueue();
  final _interrupted = <InputSample>{};
  final _finishAfter = <InputSample>{};
  final _source = Object();
  int _nextId = 0;
  int _inputId() => records?.nextInputId() ?? _nextId++;
  bool _disposed = false;
  final _finishedCutoffs = <int>[];
  bool _firstStroke = true;

  int? firstStrokePointer;

  final quiet = ValueNotifier<bool>(false);
  Timer? _quietTimer;
  int? _quietPointer;

  ui.Picture? recording;

  ui.Picture? recordingOver;

  ui.Picture? recordingBetween;

  ui.Picture? recordingAbove;
  FrameOut? lastFrame;
  FrameOut? visibleFrame;
  Size? viewport;
  double pixelRatio = 1;
  double? _recordingRatio;
  Size? _recordingSize;
  BigInt? _presentationEpoch;
  List<Object?>? _drawnWith;
  bool _onDevicePixel = false;
  bool get onDevicePixel => _onDevicePixel;
  final _coreWatch = Stopwatch();
  final _drawWatch = Stopwatch();

  void pause({required bool away}) {
    frames.restarted();
    if (!away) return;
    ink.clear();
    _finishedCutoffs.clear();
    firstStrokePointer = null;
  }

  void enqueue(PointerEvent event, InputKind kind, int arrivalUs,
      {required double refreshHz, required bool prediction, required bool hand, double scale = 1, PenHoldAction? holdAction}) {
    if (_disposed) return;
    final pan = event is PointerPanZoomUpdateEvent ? event.localPanDelta : Offset.zero;
    final device = inputDeviceOf(event.kind);
    final id = _inputId();
    final middleButton = device == InputDevice.mouse && event.buttons & kMiddleMouseButton != 0;
    records?.input(common: records!.metadata(refreshHz: refreshHz, prediction: prediction, inkLayer: ink.enabled),
      id: id, source: _source, inputType: switch (device) {
        InputDevice.touch => 'finger', InputDevice.pen => 'pen',
        InputDevice.mouse => 'mouse',
      }, arrivalUs: arrivalUs, osEventUs: event.timeStamp.inMicroseconds,
      phase: kind.name, pointer: event.pointer,
      x: event.localPosition.dx, y: event.localPosition.dy);
    final sample = InputSample(
      id: id, kind: kind, pointer: event.pointer, device: device, holdAction: holdAction,
      x: event.localPosition.dx, y: event.localPosition.dy,
      pressure: penPressure(device, event.pressure, event.pressureMin, event.pressureMax),
      timeUs: event.timeStamp.inMicroseconds,
      middleButton: middleButton,
      handPan: hand && !middleButton,
      scrollDy: event is PointerScrollEvent ? event.scrollDelta.dy : 0,
      panX: pan.dx, panY: pan.dy, scale: scale,
    );
    if (performance case final monitor?) monitor.arrivals[sample] = arrivalUs;
    _queue.add(sample);
  }

  void inkTimings(List<ui.FrameTiming> timings) {
    for (final timing in timings) {
      final start = timing.timestampInMicroseconds(ui.FramePhase.buildStart);
      final end = timing.timestampInMicroseconds(ui.FramePhase.buildFinish);
      final finished = _finishedCutoffs.any((cutoff) => start <= cutoff && cutoff <= end);
      _finishedCutoffs.removeWhere((cutoff) => start <= cutoff && cutoff <= end);
      if (finished) ink.clear();
    }
  }

  bool get drawingReleasePending => _queue.pending.any((sample) =>
      sample.pointer == input.drawingPointer && (sample.kind == InputKind.up || sample.kind == InputKind.cancel));

  bool drawingMovedBeyond(Offset rest, double slop) => _queue.pending.any((sample) =>
      sample.pointer == input.drawingPointer && sample.kind == InputKind.move &&
      (sample.holdAction == PenHoldAction.erase || (Offset(sample.x, sample.y) - rest).distanceSquared > slop * slop));

  bool pendingPenDown(int pointer) => _queue.pending.any((sample) =>
      sample.pointer == pointer && sample.device == InputDevice.pen &&
      sample.kind == InputKind.down && !_interrupted.contains(sample));

  void interruptHold(int pointer, {bool finish = false}) {
    InputSample? last;
    for (final sample in _queue.pending) {
      if (sample.pointer != pointer || sample.device != InputDevice.pen) continue;
      if (finish) {
        last = sample;
      } else {
        _interrupted.add(sample);
      }
    }
    if (last != null) {
      _finishAfter.add(last);
    } else {
      input.endPen(pointer, finish: finish);
      if (firstStrokePointer == pointer) firstStrokePointer = null;
    }
    records?.retirePointer(pointer, source: _source);
    if (_quietPointer == pointer) endQuiet();
  }

  int? _consume(InputSample sample, {SpaceKind? initialSpace}) {
    final previous = input.drawingPointer;
    final monitor = performance;
    final arrival = monitor?.arrivals[sample];
    final pageRevision = monitor != null && sample.kind == InputKind.down && (initialSpace ?? lastFrame?.spaceKind) == SpaceKind.pages
        ? controller.navigationRevision
        : null;
    final start = arrival == null ? null : nowUs();
    monitor?.applied = false;
    input.consume(sample);
    if (_finishAfter.isNotEmpty && _finishAfter.remove(sample)) {
      input.endPen(sample.pointer, finish: true);
    }
    if (monitor != null && monitor.applied) {
      final elapsed = start == null ? null : nowUs() - start;
      if (sample.kind == InputKind.down) {
        final accepted = pageRevision == null || controller.navigationRevision != pageRevision;
        monitor.inkPointer = accepted ? sample.pointer : null;
      }
      if (monitor.inkPointer == sample.pointer && arrival != null && elapsed != null) {
        monitor.meter.input(sample.device, arrival, elapsed, started: start);
      }
    }
    if (monitor != null && monitor.inkPointer != input.drawingPointer) monitor.inkPointer = null;
    return previous == input.drawingPointer ? null : previous;
  }

  void drain({bool keepPenContact = false}) {
    final samples = _queue.takeCutoff();
    for (final sample in samples) {
      if (_interrupted.contains(sample)) {
        _queue.add(sample);
      } else {
        records?.retireInput(sample.id, input.gestureFor(sample), source: _source);
        _consume(sample);
      }
    }
    if (keepPenContact) {
      input.finishGesture();
    } else {
      input.consume(InputSample(id: _inputId(), kind: InputKind.finish));
    }
    _retireDrawing();
    endQuiet();
    if (samples.isNotEmpty) controller.edited();
  }

  void _retireDrawing() {
    records?.retireSource(_source);
    firstStrokePointer = null;
  }

  void _discardPending() {
    for (final sample in _queue.takeCutoff()) {
      records?.retireInput(sample.id, 'ignored', source: _source);
    }
    _retireDrawing();
    _interrupted.clear();
    _finishAfter.clear();
  }

  void cancel({bool keepPenContact = false}) {
    _discardPending();
    input.cancel(keepPenContact: keepPenContact);
    endQuiet();
  }

  void endQuiet() {
    _quietTimer?.cancel();
    _quietPointer = null;
    quiet.value = false;
  }

  void _trackQuiet(List<InputSample> samples, Map<int, String> gestures, Map<int, int>? finished) {
    for (final sample in samples) {
      if (_quietPointer != null && finished?[sample.id] == _quietPointer) endQuiet();
      if (sample.kind == InputKind.down && gestures[sample.id] == 'draw' && _quietPointer == null) {
        onStrokeStart();
        _quietPointer = sample.pointer;
        _quietTimer?.cancel();
        _quietTimer = Timer(const Duration(milliseconds: 150), () {
          if (_quietPointer != null) quiet.value = true;
        });
      }
    }
  }

  FrameInput takeInput(Size size, {required double refreshRate, required double pixelRatio}) {
    final cutoffUs = nowUs();
    final vsyncUs = SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds;
    final samples = _queue.takeCutoff();
    if (samples.isNotEmpty) controller.edited();
    if (ink.enabled && samples.any((sample) => sample.kind == InputKind.up || sample.kind == InputKind.cancel)) {
      _finishedCutoffs.add(cutoffUs);
    }
    final intervalUs = refreshRate > 0 ? (Duration.microsecondsPerSecond / refreshRate).round() : frames.intervalUs;
    this.pixelRatio = pixelRatio;
    _coreWatch.reset();
    _drawWatch.reset();
    SpaceKind? initialSpace;
    if (viewport != size) {
      final initial = core(() => frameOf(size.width, size.height, intervalUs));
      initialSpace = initial.spaceKind;
      ingest(initial);
      viewport = size;
    }
    final inputWatch = Stopwatch()..start();
    final gestures = <int, String>{};
    Map<int, int>? finished;
    for (final sample in samples) {
      if (_interrupted.isNotEmpty && _interrupted.remove(sample)) {
        gestures[sample.id] = 'ignored';
        continue;
      }
      var gesture = input.gestureFor(sample);
      if (_consume(sample, initialSpace: initialSpace) case final owner?) (finished ??= <int, int>{})[sample.id] = owner;
      if (sample.kind == InputKind.down) {
        if (input.drawingPointer == sample.pointer) {
          gesture = 'draw';
        } else if (gesture == 'draw') {
          gesture = 'ignored';
        }
      }
      if (sample.kind != InputKind.finish) gestures[sample.id] = gesture;
    }
    inputWatch.stop();
    _trackQuiet(samples, gestures, finished);
    return (samples: samples, gestures: gestures, finished: finished, cutoffUs: cutoffUs, vsyncUs: vsyncUs, intervalUs: intervalUs,
        inputUs: inputWatch.elapsedMicroseconds);
  }

  void ingest(FrameOut frame) {
    visibleFrame = null;
    _drawWatch.start();
    try {
      presenter.update(frame);
    } finally {
      _drawWatch.stop();
    }
  }

  void align(GlobalKey key) {
    final context = key.currentContext;
    final box = context?.findRenderObject();
    final origin = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset.zero) * View.of(context!).devicePixelRatio
        : null;
    final aligned = origin != null &&
        (origin - Offset(origin.dx.roundToDouble(), origin.dy.roundToDouble())).distanceSquared < 1e-6;
    if (aligned == _onDevicePixel) return;
    _onDevicePixel = aligned;
    frames.changed(FrameReason.window);
  }

  T core<T>(T Function() run) {
    _coreWatch.start();
    try {
      return run();
    } finally {
      _coreWatch.stop();
    }
  }

  bool _stillShown(FrameOut frame, Set<FrameReason> reasons) => switch ((presenter, lastFrame)) {
    (final ScreenFramePresenter screen, final last?) =>
      reasons.every((reason) => reason.leavesCanvas) &&
          visibleFrame != null &&
          identical(screen.screenFrame, visibleFrame) &&
          sameFrame(last, frame) &&
          screen.settled(frame) &&
          listEquals(_drawnWith, [_onDevicePixel, ...screen.ownInputs]),
    _ => false,
  };

  void present(FrameOut frame, Size size,
      {required Set<FrameReason> reasons, required Map<int, ui.Image> assets, required Color deskColor,
      Color? selectionInk, Color? pageInk, Color? pagePaper, Color? pageSheet, Color? pageLine, Color? pageSubtleInk}) {
    _drawWatch.start();
    if (size != _recordingSize || pixelRatio != _recordingRatio ||
        frame.presentationEpoch != _presentationEpoch) {
      if (frame.presentationEpoch != _presentationEpoch) performance?.meter.discardSubmitted();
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
      if (selectionInk != null) style.selectionInk = selectionInk;
      if (pageInk != null) style.pageInk = pageInk;
      if (pagePaper != null) style.pagePaper = pagePaper;
      if (pageSheet != null) style.pageSheet = pageSheet;
      if (pageLine != null) style.pageLine = pageLine;
      if (pageSubtleInk != null) style.pageSubtleInk = pageSubtleInk;
    }
    if (_stillShown(frame, reasons)) {
      lastFrame = frame;
      _drawWatch.stop();
      return;
    }
    presenter.viewport = size;
    final report = const bool.fromEnvironment('CPU_SELECTION_RELEASE') ? onReleaseRecording : null;
    final start = report == null ? 0 : _drawWatch.elapsedMicroseconds;
    presenter.update(frame);
    final updated = report == null ? 0 : _drawWatch.elapsedMicroseconds;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    if (presenter case final ScreenFramePresenter screen) {
      final paintStart = report == null ? 0 : _drawWatch.elapsedMicroseconds;
      screen.paintScreen(canvas, frame, pixelRatio: pixelRatio, deviceAligned: _onDevicePixel, selectionChrome: false);
      report?.call(updated - start, _drawWatch.elapsedMicroseconds - paintStart);
      final shown = screen.screenFrame;
      if (shown == null && visibleFrame != null) {
        recorder.endRecording().dispose();
        lastFrame = frame;
        _drawWatch.stop();
        return;
      }
      visibleFrame = shown;
      _drawnWith = identical(shown, frame) ? [_onDevicePixel, ...screen.ownInputs] : null;
    } else {
      presenter.paint(canvas, frame, pixelRatio: _onDevicePixel ? pixelRatio : null);
      visibleFrame = frame;
    }
    recording?.dispose();
    recording = recorder.endRecording();
    recordingOver?.dispose();
    recordingOver = null;
    recordingBetween?.dispose();
    recordingBetween = null;
    recordingAbove?.dispose();
    recordingAbove = null;
    if (presenter case final LayeredPresenter layered) {
      ui.Picture layer(void Function(ui.Canvas) paint) {
        final recorder = ui.PictureRecorder();
        paint(ui.Canvas(recorder));
        return recorder.endRecording();
      }

      if (layered.leftOver) recordingOver = layer(layered.paintOver);
      if (layered.leftBetween) recordingBetween = layer(layered.paintBetween);
      if (layered.leftAbove) recordingAbove = layer(layered.paintAbove);
    }
    lastFrame = frame;
    _drawWatch.stop();
  }

  void invalidatePresentation({bool inkRemoved = false}) {
    if (inkRemoved) performance?.meter.discardUnpainted();
    if (presenter case final ScreenFramePresenter screen) screen.invalidateScreen();
    visibleFrame = null;
  }

  void record(FrameOut frame, FrameInput taken, {required Set<FrameReason> reasons, required double refreshHz, required bool prediction}) {
    final FrameInput(:samples, :gestures, :finished) = taken;
    for (final sample in samples) {
      if (_firstStroke && sample.kind == InputKind.down && gestures[sample.id] == 'draw') {
        _firstStroke = false;
        firstStrokePointer = sample.pointer;
      }
    }
    final firstStroke = firstStrokePointer != null;
    if (finished?.containsValue(firstStrokePointer) == true) firstStrokePointer = null;
    final records = this.records;
    if (records == null && performance == null) return;
    final inkPath = presenter is InkPathReporter ? (presenter as InkPathReporter).lastInkPathName : null;
    if (performance case final monitor?) {
      monitor.meter.submitted(frame,
          refresh: refreshHz, drawUs: _drawWatch.elapsedMicroseconds,
          renderer: InkRenderer.byPath[inkPath] ?? InkRenderer.unavailable,
          containsInk: frame.activeTransform != null || frame.tiles.isNotEmpty ||
          frame.pages.any((page) => page.activeTransform != null || page.tiles.isNotEmpty));
    }
    if (records == null) return;
    records.frame(common: records.metadata(refreshHz: refreshHz, prediction: prediction, inkLayer: ink.enabled),
      source: _source, vsyncUs: taken.vsyncUs, cutoffUs: taken.cutoffUs, inputs: gestures, finished: finished,
      inputUs: taken.inputUs, coreUs: _coreWatch.elapsedMicroseconds,
      drawUs: _drawWatch.elapsedMicroseconds,
      memoryBytes: records.recordFrameMemory ? residentBytes() : null,
      pictureBytes: memory.used,
      firstUse: firstStroke ? 'first_stroke' : null,
      inkPath: inkPath,
      reasons: [for (final reason in reasons) reason.name],
      activeTip: _xy(frame.activeTip), activeLast: _xy(frame.activeLast));
  }

  void dispose() {
    performance?.dispose(drain: true);
    performance = null;
    _disposed = true;
    _discardPending();
    _quietTimer?.cancel();
    quiet.dispose();
    recording?.dispose();
    recordingOver?.dispose();
    recordingBetween?.dispose();
    recordingAbove?.dispose();
  }
}

List<double>? _xy(ScreenPoint? point) => point == null ? null : [point.x, point.y];

InputDevice inputDeviceOf(PointerDeviceKind kind) => switch (kind) {
  PointerDeviceKind.touch => InputDevice.touch,
  PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => InputDevice.pen,
  _ => InputDevice.mouse,
};
