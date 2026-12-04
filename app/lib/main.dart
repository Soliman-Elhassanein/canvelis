import 'dart:async';
import 'dart:developer' as developer;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'canvas.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'local_store.dart';
import 'records.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  await openLocalCanvas(LocalStore());
}

Future<void> openLocalCanvas(LocalStore store) async {
  final messenger = GlobalKey<ScaffoldMessengerState>();
  late final CanvasStartup startup;
  startup = await CanvasStartup.open(store, onSaveFailure: (error) {
    developer.log('Saving the canvas failed', error: error);
    messenger.currentState
      ?..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: const Text("Couldn't save your ink. We'll try again on your next edit."),
        action: SnackBarAction(label: 'Try again', onPressed: () {
          unawaited(startup.autosave?.flush());
        }),
      ));
  });
  runApp(SpikeApp(autosave: startup.autosave, messenger: messenger));
  if (startup.openFailed) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      messenger.currentState?.showSnackBar(const SnackBar(
        content: Text("Couldn't open your saved ink. The file was kept for recovery. "
          "New edits won't be saved in this session."),
      ));
    });
  }
}

/// What the app starts from: the saved canvas reopened, a fresh canvas that autosaves,
/// or a safe fallback. The fallback runs in memory only, because the file on disk could
/// not be read or parsed: that file is kept untouched, so the first edit can never
/// overwrite it, while the app itself stays usable.
class CanvasStartup {
  const CanvasStartup._(this.autosave, {this.openFailed = false});

  /// The autosave that persists edits, or null in the fallback session.
  final Autosave? autosave;
  final bool openFailed;

  /// Reads the saved canvas and decides what the app starts from. The app always opens:
  /// a read or parse failure is logged and becomes a fallback session.
  static Future<CanvasStartup> open(LocalStore store,
      {void Function(Object error)? onSaveFailure}) async {
    Uint8List? saved;
    try {
      saved = await store.read();
    } catch (error, stack) {
      developer.log('Reading the saved canvas failed; it is kept and this session stays in memory',
        error: error, stackTrace: stack);
      return const CanvasStartup._(null, openFailed: true);
    }
    if (saved == null) {
      return CanvasStartup._(Autosave(store, onFailure: onSaveFailure));
    }
    try {
      final canvasId = await core.openDocument(bytes: saved);
      return CanvasStartup._(Autosave(store, canvasId: canvasId, onFailure: onSaveFailure));
    } catch (error, stack) {
      developer.log('Opening the saved canvas failed; it is kept and this session stays in memory',
        error: error, stackTrace: stack);
      return const CanvasStartup._(null, openFailed: true);
    }
  }
}

void startCanvasSession() {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  runApp(const SpikeApp());
}

class SpikeApp extends StatelessWidget {
  const SpikeApp({super.key, this.autosave, this.messenger});

  final Autosave? autosave;
  final GlobalKey<ScaffoldMessengerState>? messenger;

  @override
  Widget build(BuildContext context) => MaterialApp(
    scaffoldMessengerKey: messenger,
    home: CanvasScreen(autosave: autosave),
  );
}

class CanvasScreen extends StatefulWidget {
  const CanvasScreen({super.key, this.records, this.inkLayer = true, this.pictures, this.autosave});

  final RunRecords? records;
  final bool inkLayer;
  final TilePictures? pictures;
  final Autosave? autosave;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

class _CanvasScreenState extends State<CanvasScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// A save on quit gets this long before the app closes without waiting for it.
  static const _quitSaveTimeout = Duration(seconds: 5);

  final _queue = InputQueue();
  late final CanvasInput _input;
  late final _pictures = widget.pictures ?? TilePictures();
  late final RunRecords _records;
  late final InkLayer _ink;
  late final Autosave? _autosave = widget.autosave;
  final _finishedCutoffs = <int>[];
  ui.Picture? _recording;
  bool _firstStroke = true;
  int? _firstStrokePointer;
  late final Ticker _ticker;
  int _nextId = 0;
  bool _prediction = false;
  bool _inkWanted = false;
  core.Tool _tool = core.Tool.draw;
  double _smoothing = 0.5;
  final _toolbar = GlobalKey();
  double? _canvasTop;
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
    core.setTool(tool: _tool);
    core.setSmoothing(strength: _smoothing);
    if (widget.inkLayer && InkLayer.enabledByDefault) {
      _inkWanted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncInk());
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

  /// The native layer draws live pen ink only, so it is off while an eraser is selected.
  Future<void> _syncInk() async {
    if (!mounted) return;
    final enabled = _inkWanted && _tool == core.Tool.draw;
    if (enabled != _ink.enabled) {
      await _ink.setEnabled(enabled);
      await _ink.setPrediction(_prediction);
    }
    core.setPrediction(on_: _prediction && !_ink.enabled);
    if (mounted) setState(() {});
  }

  void _selectTool(core.Tool tool) {
    core.setTool(tool: tool);
    setState(() => _tool = tool);
    _syncInk();
  }

  void _measureToolbar() {
    final box = _toolbar.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final top = box.localToGlobal(Offset(0, box.size.height)).dy;
    if (top == _canvasTop) return;
    _canvasTop = top;
    _ink.setCanvasTop(top);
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
      pressure: penPressure(device, event.pressure, event.pressureMin, event.pressureMax),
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

  /// Ends any live gesture and applies the queued edits now, instead of at the next frame.
  /// Drained input marks the autosave dirty, so a following flush persists it.
  void _drainQueue() {
    _queue.add(InputSample(id: _nextId++, kind: InputKind.finish));
    final samples = _queue.takeCutoff();
    _consume(samples);
    if (samples.any((sample) => sample.kind != InputKind.finish)) _autosave?.edited();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _previousTick = null;
    if (state != AppLifecycleState.resumed) {
      _ink.clear();
      _finishedCutoffs.clear();
      _firstStrokePointer = null;
      _drainQueue();
      unawaited(_autosave?.flush());
    }
  }

  /// The awaitable quit boundary: queued edits are applied and persisted before the app
  /// closes. A failed or stalled save never blocks closing.
  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    _drainQueue();
    try {
      await _autosave?.flush().timeout(_quitSaveTimeout);
    } catch (error, stack) {
      developer.log('Saving the canvas on quit failed; closing anyway', error: error, stackTrace: stack);
    }
    return ui.AppExitResponse.exit;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    SchedulerBinding.instance.removeTimingsCallback(_records.timings);
    SchedulerBinding.instance.removeTimingsCallback(_inkTimings);
    _ink.clear();
    _ink.dispose();
    _ticker.dispose();
    _drainQueue();
    unawaited(_autosave?.flush());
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
      if (samples.isNotEmpty) _autosave?.edited();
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
      WidgetsBinding.instance.addPostFrameCallback((_) => _measureToolbar());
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
            key: _toolbar,
            elevation: 2,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
                for (final (tool, icon, label) in const [
                  (core.Tool.draw, Icons.edit, 'Pen'),
                  (core.Tool.erasePart, Icons.auto_fix_normal, 'Erase part'),
                  (core.Tool.eraseStroke, Icons.delete_sweep, 'Erase stroke'),
                ])
                  IconButton(isSelected: _tool == tool, icon: Icon(icon), tooltip: label,
                    onPressed: () => _selectTool(tool)),
                IconButton(icon: const Icon(Icons.undo), tooltip: 'Undo',
                  onPressed: core.canUndo() ? () { setState(core.undo); _autosave?.edited(); } : null),
                IconButton(icon: const Icon(Icons.redo), tooltip: 'Redo',
                  onPressed: core.canRedo() ? () { setState(core.redo); _autosave?.edited(); } : null),
                const Text('Smoothing'),
                SizedBox(width: 120, child: Slider(value: _smoothing, onChanged: (value) {
                  core.setSmoothing(strength: value);
                  setState(() => _smoothing = value);
                })),
                const Text('Prediction'),
                Switch(value: _prediction, onChanged: (value) {
                  core.setPrediction(on_: value && !_ink.enabled);
                  _ink.setPrediction(value);
                  setState(() => _prediction = value);
                }),
                if (InkLayer.supported && !InkLayer.enabledByDefault) ...[
                  const Text('Ink layer'),
                  Switch(value: _inkWanted, onChanged: (value) {
                    _inkWanted = value;
                    _syncInk();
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
