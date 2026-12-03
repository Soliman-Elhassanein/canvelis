import 'dart:developer' as developer;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'canvas.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'records.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  startCanvasSession();
}

void startCanvasSession() {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  runApp(const SpikeApp());
}

class SpikeApp extends StatelessWidget {
  const SpikeApp({super.key});

  @override
  Widget build(BuildContext context) => const MaterialApp(home: CanvasScreen());
}

class CanvasScreen extends StatefulWidget {
  const CanvasScreen({super.key, this.records, this.inkLayer = true, this.pictures});

  final RunRecords? records;
  final bool inkLayer;
  final TilePictures? pictures;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

class _CanvasScreenState extends State<CanvasScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _queue = InputQueue();
  late final CanvasInput _input;
  late final _pictures = widget.pictures ?? TilePictures();
  late final RunRecords _records;
  late final InkLayer _ink;
  final _finishedCutoffs = <int>[];
  ui.Picture? _recording;
  bool _firstStroke = true;
  int? _firstStrokePointer;
  late final Ticker _ticker;
  int _nextId = 0;
  bool _prediction = false;
  Size? _viewport;
  Duration? _previousTick;
  int _tickIntervalUs = 0;

  @override
  void initState() {
    super.initState();
    core.invalidateTiles();
    _records = widget.records ?? RunRecords();
    _ink = InkLayer(_records.nativeSamples);
    _input = CanvasInput(_CanvasInputSink(_ink));
    if (widget.inkLayer && InkLayer.enabledByDefault) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await _ink.setEnabled(true);
        await _ink.setPrediction(_prediction);
        core.setPrediction(on_: _prediction && !_ink.enabled);
        if (mounted) setState(() {});
      });
    }
    SchedulerBinding.instance.addTimingsCallback(_records.timings);
    SchedulerBinding.instance.addTimingsCallback(_inkTimings);
    WidgetsBinding.instance.addObserver(this);
    core.setPrediction(on_: false);
    _ticker = createTicker((elapsed) {
      final previous = _previousTick;
      if (previous != null) {
        _tickIntervalUs = (elapsed - previous).inMicroseconds;
      }
      _previousTick = elapsed;
      setState(() {});
    })..start();
  }

  void _enqueue(PointerEvent event, InputKind kind, int arrivalUs) {
    final device = switch (event.kind) {
      PointerDeviceKind.touch => InputDevice.touch,
      PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => InputDevice.pen,
      _ => InputDevice.mouse,
    };
    final id = _nextId++;
    _records.input(common: _records.metadata(
      refreshHz: View.of(context).display.refreshRate, prediction: _prediction,
      inkLayer: _ink.enabled),
      id: id, inputType: switch (device) {
        InputDevice.touch => 'finger', InputDevice.pen => 'pen',
        InputDevice.mouse => 'mouse',
      }, arrivalUs: arrivalUs, osEventUs: event.timeStamp.inMicroseconds,
      phase: kind.name, pointer: event.pointer,
      x: event.localPosition.dx, y: event.localPosition.dy);
    _queue.add(InputSample(
      id: id, kind: kind, pointer: event.pointer, device: device,
      x: event.localPosition.dx, y: event.localPosition.dy,
      pressure: event.pressureMax > event.pressureMin ? event.pressure : null,
      timeUs: event.timeStamp.inMicroseconds,
      middleButton: event.buttons & kMiddleMouseButton != 0,
      scrollDy: event is PointerScrollEvent ? event.scrollDelta.dy : 0,
    ));
  }

  void _inkTimings(List<ui.FrameTiming> timings) {
    for (final timing in timings) {
      final start = timing.timestampInMicroseconds(ui.FramePhase.buildStart);
      final end = timing.timestampInMicroseconds(ui.FramePhase.buildFinish);
      final finished = _finishedCutoffs.any((cutoff) => start <= cutoff && cutoff <= end);
      _finishedCutoffs.removeWhere((cutoff) => start <= cutoff && cutoff <= end);
      if (finished) _ink.clear();
    }
  }

  void _consume(List<InputSample> samples) {
    for (final sample in samples) {
      _input.consume(sample);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _previousTick = null;
    if (state != AppLifecycleState.resumed) {
      _ink.clear();
      _finishedCutoffs.clear();
      _queue.add(InputSample(id: _nextId++, kind: InputKind.finish));
      _firstStrokePointer = null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    SchedulerBinding.instance.removeTimingsCallback(_records.timings);
    SchedulerBinding.instance.removeTimingsCallback(_inkTimings);
    _ink.clear();
    _ink.dispose();
    _ticker.dispose();
    _queue.add(InputSample(id: _nextId++, kind: InputKind.finish));
    _consume(_queue.takeCutoff());
    _pictures.dispose();
    _recording?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.white,
    body: LayoutBuilder(builder: (context, constraints) {
      final cutoffUs = _records.nowUs();
      final vsyncUs = SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds;
      final samples = _queue.takeCutoff();
      if (_ink.enabled && samples.any((sample) =>
          sample.kind == InputKind.up || sample.kind == InputKind.cancel)) {
        _finishedCutoffs.add(cutoffUs);
      }
      final refreshRate = View.of(context).display.refreshRate;
      final intervalUs = refreshRate > 0
          ? (Duration.microsecondsPerSecond / refreshRate).round()
          : _tickIntervalUs;
      final viewport = Size(constraints.maxWidth, constraints.maxHeight);
      final coreWatch = Stopwatch();
      final drawWatch = Stopwatch();
      if (_viewport != viewport) {
        coreWatch.start();
        final initial = core.frame(width: viewport.width, height: viewport.height,
          frameIntervalUs: BigInt.from(intervalUs));
        coreWatch.stop();
        drawWatch.start();
        _pictures.update(initial);
        drawWatch.stop();
        _viewport = viewport;
      }
      final inputWatch = Stopwatch()..start();
      final gestures = <int, String>{};
      for (final sample in samples) {
        if (sample.kind != InputKind.finish) gestures[sample.id] = _input.gestureFor(sample);
        _input.consume(sample);
      }
      inputWatch.stop();
      coreWatch.start();
      final frame = core.frame(width: constraints.maxWidth, height: constraints.maxHeight,
        frameIntervalUs: BigInt.from(intervalUs));
      coreWatch.stop();
      drawWatch.start();
      _pictures.update(frame);
      _recording?.dispose();
      final recorder = ui.PictureRecorder();
      _pictures.paint(ui.Canvas(recorder), frame);
      _recording = recorder.endRecording();
      drawWatch.stop();
      for (final sample in samples) {
        if (_firstStroke && sample.kind == InputKind.down &&
            gestures[sample.id] == 'draw') {
          _firstStroke = false;
          _firstStrokePointer = sample.pointer;
        }
      }
      final firstStroke = _firstStrokePointer != null;
      if (samples.any((s) => s.pointer == _firstStrokePointer &&
          (s.kind == InputKind.up || s.kind == InputKind.cancel)) ||
          samples.any((s) => s.device == InputDevice.touch &&
            gestures[s.id] == 'zoom')) { _firstStrokePointer = null; }
      _records.frame(common: _records.metadata(
        refreshHz: refreshRate, prediction: _prediction, inkLayer: _ink.enabled),
        vsyncUs: vsyncUs, cutoffUs: cutoffUs, inputs: gestures,
        inputUs: inputWatch.elapsedMicroseconds, coreUs: coreWatch.elapsedMicroseconds,
        drawUs: drawWatch.elapsedMicroseconds, memoryBytes: residentBytes(),
        firstUse: firstStroke ? 'first_stroke' : null,
        activeTip: _xy(frame.activeTip), activeLast: _xy(frame.activeLast));
      return Stack(children: [
        Positioned.fill(child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            final arrival = _records.nowUs();
            _enqueue(event, InputKind.down, arrival);
          },
          onPointerMove: (event) {
            final arrival = _records.nowUs();
            _enqueue(event, InputKind.move, arrival);
          },
          onPointerUp: (event) {
            final arrival = _records.nowUs();
            _enqueue(event, InputKind.up, arrival);
          },
          onPointerCancel: (event) {
            final arrival = _records.nowUs();
            _enqueue(event, InputKind.cancel, arrival);
          },
          onPointerSignal: (event) {
            final arrival = _records.nowUs();
            if (event is PointerScrollEvent) {
              GestureBinding.instance.pointerSignalResolver.register(
                event, (event) => _enqueue(event, InputKind.wheel, arrival));
            }
          },
          child: CustomPaint(painter: CanvasPainter(frame, _pictures, recording: _recording)),
        )),
        Positioned(top: 0, left: 0, right: 0, child: SafeArea(
          child: Align(alignment: Alignment.topCenter, child: Material(
            elevation: 2,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
                const Text('Prediction'),
                Switch(value: _prediction, onChanged: (value) {
                  core.setPrediction(on_: value && !_ink.enabled);
                  _ink.setPrediction(value);
                  setState(() => _prediction = value);
                }),
                if (InkLayer.supported && !InkLayer.enabledByDefault) ...[
                  const Text('Ink layer'),
                  Switch(value: _ink.enabled, onChanged: (value) async {
                    await _ink.setEnabled(value);
                    await _ink.setPrediction(_prediction);
                    core.setPrediction(on_: _prediction && !value);
                    if (mounted) setState(() {});
                  }),
                ],
                TextButton(onPressed: () async {
                  try {
                    await _records.export();
                  } catch (error, stack) {
                    developer.log('Record export failed', error: error, stackTrace: stack);
                  }
                }, child: const Text('Export')),
              ]),
            ),
          )),
        )),
      ]);
    }),
  );
}

class _CanvasInputSink implements InputSink {
  _CanvasInputSink(this._ink);

  final InkLayer _ink;

  @override
  void cancel() {
    core.cancelStroke();
    _ink.clear();
  }

  @override
  void down(InputSample sample) => core.pointerDown(
    id: BigInt.from(sample.pointer), x: sample.x, y: sample.y,
    pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void move(InputSample sample) => core.pointerMove(
    id: BigInt.from(sample.pointer), x: sample.x, y: sample.y,
    pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void up(InputSample sample) => core.pointerUp(
    id: BigInt.from(sample.pointer), tUs: BigInt.from(sample.timeUs));

  @override
  void finish() => core.finishStroke();

  @override
  void pan(double dx, double dy) => core.pan(dx: dx, dy: dy);

  @override
  void zoom(double x, double y, double factor) {
    core.zoomAt(x: x, y: y, factor: factor);
  }
}


List<double>? _xy(core.ScreenPoint? point) => point == null ? null : [point.x, point.y];
