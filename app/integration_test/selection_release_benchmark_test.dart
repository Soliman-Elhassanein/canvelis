import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data' show TypedData, Uint32List;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas_feed.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_benchmark_metrics.dart' show summarizeMicros;
import 'vello_parity.dart';

const _size = Size(1440, 900);
const _delta = Offset(64, 48);
const _steps = 8;
const _rounds = 20;
const _enabled = bool.fromEnvironment('CPU_SELECTION_RELEASE');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final probe = _Bridge();
  if (_enabled) setUpAll(() => RustLib.init(handler: probe));
  testWidgets('one highlighter mark survives every CPU release frame', (tester) async {
    await _mount(tester, binding, 0);
    (canvasPainter(tester).presenter as FlutterPresenter).overlap = HighlighterOverlap.darken;
    final center = tester.getCenter(canvasFinder);
    final blank = await screenPixels(1);
    await tapDockTool(tester, 'Highlighter');
    await tester.pump();
    await drawStroke(tester, center.translate(-80, 0), center.translate(80, 0));
    final single = await screenPixels(1);
    await _selectTool(tester);
    final original = await _save();
    final history = core.debugSessionStats().undoLen;
    final drag = await _drag(tester, 1);
    final held = await screenPixels(1);
    final origin = _size.center(Offset.zero);
    int pixel(ByteData image, Offset at) => image.getUint32(4 * (at.dy.toInt() * _size.width.toInt() + at.dx.toInt()));
    void verify(ByteData image) {
      for (final dx in [-52.0, -47.0, -42.0]) {
        final source = origin.translate(dx, 0);
        final target = source + _delta;
        expect(channelGap(pixel(single, source), pixel(blank, source)), greaterThan(3));
        expect(channelGap(pixel(image, source), pixel(blank, source)), lessThanOrEqualTo(3), reason: 'old mark');
        expect(channelGap(pixel(image, target), pixel(single, source)), lessThanOrEqualTo(3), reason: 'one moved mark');
      }
    }
    verify(held);
    await _release(tester, drag, inspect: () async => verify(await screenPixels(1)));
    await _undo(tester, original, history, 1);
  }, skip: !_enabled);

  testWidgets('app CPU selection pointer-up to committed and settled recordings by load', (tester) async {
    final timings = <ui.FrameTiming>[];
    binding.addTimingsCallback(timings.addAll);
    addTearDown(() => binding.removeTimingsCallback(timings.addAll));
    for (final load in const {1000: 105, 10000: 1050, 100000: 10419}.entries) {
      await _mount(tester, binding, load.key);
      await _selectTool(tester);
      final original = await _save();
      final history = core.debugSessionStats().undoLen;
      final samples = <_Sample>[];
      for (var i = 0; i < _rounds; i++) {
        final drag = await _drag(tester, load.value);
        final costs = _Costs();
        probe.active = costs;
        CanvasFeed.onReleaseRecording = costs.record;
        try {
          samples.add(await _release(tester, drag, costs: costs, dense: load.key == 100000));
        } finally {
          CanvasFeed.onReleaseRecording = null;
          probe.active = null;
        }
        expect(core.selectionCount(), load.value);
        await _undo(tester, original, history, load.key);
      }
      await _report(tester, load.key, load.value, samples, timings);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !_enabled, timeout: const Timeout(Duration(minutes: 10)));
}

Future<void> _mount(WidgetTester tester, IntegrationTestWidgetsFlutterBinding binding, int load) async {
  final policy = RendererPolicy.fromEnvironment();
  expect(policy.modeName, 'vello_cpu');
  expect(policy.composeEnabled, isFalse);
  final previous = binding.framePolicy;
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  addTearDown(() => binding.framePolicy = previous);
  core.loadScene(seed: BigInt.zero, strokes: load);
  await tester.pumpWidget(appAt(_size));
  await tester.pump();
  expect(tester.getSize(canvasFinder), _size);
  final presenter = canvasPainter(tester).presenter as FlutterPresenter;
  expect(presenter.vello, isNotNull);
  expect(presenter.vello, isNot(isA<DirectVelloTiles>()));
}

Future<void> _selectTool(WidgetTester tester) async {
  await tapDockTool(tester, 'Select');
  await tester.pump();
  core.setSelectMode(mode: core.SelectMode.rectangle);
  await settle(tester);
}

Future<Uint8List> _save() => core.saveDocument(canvasId: Uint8List(16));

Future<void> _undo(WidgetTester tester, Uint8List original, BigInt history, int load) async {
  final stats = core.debugSessionStats();
  expect(stats.undoLen, history + BigInt.one);
  expect(stats.strokeCount, BigInt.from(load));
  expect(listEquals(await _save(), original), isFalse);
  await tapDockTool(tester, 'Undo');
  await tester.pump();
  expect(core.selectionCount(), 0);
  expect(core.debugSessionStats().undoLen, history);
  expect(listEquals(await _save(), original), isTrue, reason: 'Undo must restore the scene byte for byte');
}

Future<TestGesture> _drag(WidgetTester tester, int selected) async {
  final presenter = canvasPainter(tester).presenter as FlutterPresenter;
  await pumpUntil(tester, () => presenter.settled(canvasPainter(tester).frame) && presenter.vello!.debugPending == 0,
      waitingFor: 'CPU selection fixture');
  final center = tester.getCenter(canvasFinder);
  final box = await tester.startGesture(center.translate(-126, -126), kind: PointerDeviceKind.mouse);
  await tester.pump();
  await box.moveTo(center.translate(126, 126));
  await tester.pump();
  await box.up();
  await tester.pump();
  expect(core.selectionCount(), selected);
  final drag = await tester.startGesture(center, kind: PointerDeviceKind.mouse);
  await tester.pump();
  for (var i = 1; i <= _steps; i++) {
    await drag.moveTo(center + _delta * (i / _steps), timeStamp: Duration(microseconds: i * 16667));
    await tester.pump();
  }
  final held = canvasPainter(tester).presentedFrame!.selection!;
  expect(held.pivot, hasLength(2));
  expect(held.moved, orderedEquals([_delta.dx, _delta.dy]));
  return drag;
}

class _Phases {
  int pointerUpUs = 0;
  int frameUs = 0;
  int recordings = 0;
  int updateUs = 0;
  int paintUs = 0;
  int screenUs = 0;
}

class _Costs {
  final phases = <int, _Phases>{};

  _Phases get current => phases.putIfAbsent(ui.PlatformDispatcher.instance.frameData.frameNumber, _Phases.new);

  void record(int updateUs, int paintUs) {
    current
      ..recordings += 1
      ..updateUs += updateUs
      ..paintUs += paintUs;
  }

  int pendingAtUp = 0;
  int tileDispatchUs = 0;
  int screenBridgeUs = 0;
  int inputBytes = 0;
  int runBytes = 0;

  void count(List<dynamic> values) {
    for (final value in values.whereType<TypedData>()) {
      inputBytes += value.lengthInBytes;
    }
  }
}

class _Bridge extends BaseHandler {
  _Costs? active;

  @override
  Future<S> executeNormal<S, E extends Object>(NormalTask<S, E> task) {
    final costs = active;
    if (costs == null || task.constMeta.debugName != 'rasterize_ink_fills') return super.executeNormal(task);
    final start = developer.Timeline.now;
    final future = super.executeNormal(task);
    costs.tileDispatchUs += developer.Timeline.now - start;
    costs.count(task.argValues);
    return future;
  }

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final costs = active;
    if (costs == null) return super.executeSync(task);
    final name = task.constMeta.debugName;
    if (name == 'frame' || name == 'pointer_up') {
      final start = developer.Timeline.now;
      final result = super.executeSync(task);
      final elapsed = developer.Timeline.now - start;
      if (name == 'frame') {
        costs.current.frameUs += elapsed;
      } else {
        costs.current.pointerUpUs += elapsed;
      }
      return result;
    }
    if (name != 'vello_screen_runs') return super.executeSync(task);
    final start = developer.Timeline.now;
    final runs = super.executeSync(task);
    final elapsed = developer.Timeline.now - start;
    costs.screenBridgeUs += elapsed;
    costs.current.screenUs += elapsed;
    costs.count(task.argValues);
    if (runs is Uint32List) costs.runBytes += runs.lengthInBytes;
    return runs;
  }
}

typedef _Sample = ({int input, int dispatch, int first, int last, int idle, List<int> frames, _Costs costs});

Future<_Sample> _release(WidgetTester tester, TestGesture drag,
    {_Costs? costs, bool dense = false, Future<void> Function()? inspect}) async {
  final held = canvasPainter(tester);
  final bounds = held.presentedFrame!.selection!.bounds;
  final presenter = held.presenter as FlutterPresenter;
  final packedBefore = presenter.committedAxisBatches;
  final tiles = presenter.vello!;
  final frames = <int>[];
  var previous = held.recording!;
  int? first;
  var last = -1;
  var idle = false;
  costs ??= _Costs();
  costs.pendingAtUp = tiles.debugPending;
  final input = developer.Timeline.now;
  await drag.up(timeStamp: const Duration(microseconds: (_steps + 1) * 16667));
  final dispatch = developer.Timeline.now - input;
  for (var attempt = 0; attempt < 120; attempt++) {
    tester.binding.addPostFrameCallback((_) => frames.add(ui.PlatformDispatcher.instance.frameData.frameNumber));
    await tester.pump();
    final observed = developer.Timeline.now;
    expect(frames, hasLength(attempt + 1));
    final painter = canvasPainter(tester);
    final shown = painter.presentedFrame!;
    final selection = shown.selection!;
    expect(identical(shown, presenter.screenFrame), isTrue);
    expect(presenter.lastInkPath.name, 'cpuReadback');
    expect(presenter.lastCompositionPath.name, 'flutterPaper');
    expect(tiles.debugGpuDraws, 0);
    expect(selection.hasInk, isTrue);
    expect(selection.bounds, hasLength(4));
    for (var i = 0; i < 4; i++) {
      expect(selection.bounds[i], closeTo(bounds[i], 0.01), reason: 'release moved the selection');
    }
    await inspect?.call();
    final fresh = !identical(previous, painter.recording);
    if (fresh) {
      previous = painter.recording!;
      expect(identical(shown, painter.frame), isTrue);
      expect(selection.pivot, isEmpty);
      expect(selection.moved, isEmpty);
      if (first == null && dense && presenter.packCommittedAxis) {
        expect(presenter.committedAxisBatches, greaterThan(packedBefore),
            reason: '100k first committed frame must pack pending CPU tiles');
      }
      first ??= frames.last;
      last = frames.last;
    }
    final drained = presenter.settled(shown) && tiles.debugPending == 0;
    if (first != null && idle && drained && !fresh) {
      return (input: input, dispatch: dispatch, first: first, last: last, idle: observed - input, frames: frames, costs: costs);
    }
    idle = drained;
  }
  fail('Release did not settle in 120 pumps, first=$first last=$last pending=${tiles.debugPending}');
}

Future<void> _report(WidgetTester tester, int load, int selected, List<_Sample> samples, List<ui.FrameTiming> timings) async {
  final expected = samples.expand((s) => s.frames).toList();
  final missing = expected.toSet();
  expect(missing, hasLength(expected.length), reason: 'A release frame was assigned twice');
  final matched = <int, ui.FrameTiming>{};
  var cursor = 0;
  final wait = Stopwatch()..start();
  while (missing.isNotEmpty && wait.elapsed < const Duration(seconds: 10)) {
    while (cursor < timings.length) {
      final timing = timings[cursor++];
      final id = timing.frameNumber;
      if (matched.containsKey(id)) fail('Duplicate timing for release frame $id');
      if (missing.remove(id)) matched[id] = timing;
    }
    if (missing.isNotEmpty) await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  expect(missing, isEmpty, reason: 'Missing release frame timings for load $load');
  final view = ui.PlatformDispatcher.instance.view(id: tester.view.viewId)!;
  final hz = view.display.refreshRate;
  final interval = hz.isFinite && hz > 0 ? (1000000 / hz).round() : 16667;
  for (final sample in samples) {
    for (final id in sample.frames) {
      expect(matched[id]!.timestampInMicroseconds(ui.FramePhase.buildStart), greaterThanOrEqualTo(sample.input));
    }
  }
  debugPrintSynchronously('CPU_SELECTION_RELEASE ${jsonEncode({
    'load': load,
    'selected': selected,
    'path': 'cpuReadback/flutterPaper',
    'role': 'release_window',
    'dpr': view.devicePixelRatio,
    'matched_frames': matched.length,
    'late_first_recording': samples.where((s) => s.first != s.frames.first).length,
    'same_first_and_last': samples.where((s) => s.first == s.last).length,
    'pending_at_up': samples.where((s) => s.costs.pendingAtUp > 0).length,
    'raster_typed_input_bytes': samples.fold<int>(0, (n, s) => n + s.costs.inputBytes),
    'screen_run_output_bytes': samples.fold<int>(0, (n, s) => n + s.costs.runBytes),
    'tile_submit_including_serialize': summarizeMicros([for (final s in samples) s.costs.tileDispatchUs]),
    'sync_screen_bridge_including_raster': summarizeMicros([for (final s in samples) s.costs.screenBridgeUs]),
    'pointer_up_dispatch': summarizeMicros([for (final s in samples) s.dispatch]),
    'pointer_up_to_verified_idle_wall': summarizeMicros([for (final s in samples) s.idle]),
  })}');
  final roles = <String, int Function(_Sample)>{
    'first_post_up': (s) => s.frames.first,
    'first_committed': (s) => s.first,
    'last_committed': (s) => s.last,
  };
  for (final role in roles.entries) {
    final frames = [for (final s in samples) matched[role.value(s)]!];
    final phases = [for (final s in samples) s.costs.phases[role.value(s)]];
    for (final (i, phase) in phases.indexed) {
      if (role.value(samples[i]) == samples[i].first || role.value(samples[i]) == samples[i].last) {
        expect(phase?.recordings, greaterThan(0), reason: 'Missing recording timing for ${frames[i].frameNumber}');
      }
    }
    final latency = [
      for (final (i, timing) in frames.indexed)
        timing.timestampInMicroseconds(ui.FramePhase.rasterFinish) - samples[i].input,
    ];
    debugPrintSynchronously('CPU_SELECTION_RELEASE ${jsonEncode({
      'load': load,
      'selected': selected,
      'path': 'cpuReadback/flutterPaper',
      'role': role.key,
      'interval_us': interval,
      'reported_hz': hz.isFinite && hz > 0 ? hz : null,
      'over_interval': latency.where((us) => us > interval).length,
      'input_to_build_start': summarizeMicros([
        for (final (i, timing) in frames.indexed)
          timing.timestampInMicroseconds(ui.FramePhase.buildStart) - samples[i].input,
      ]),
      'pointer_up_to_raster_finish': summarizeMicros(latency),
      'recorded_frames': phases.where((p) => (p?.recordings ?? 0) > 0).length,
      'core_pointer_up': summarizeMicros([for (final p in phases) p?.pointerUpUs ?? 0]),
      'core_frame': summarizeMicros([for (final p in phases) p?.frameUs ?? 0]),
      'presenter_update': summarizeMicros([for (final p in phases) p?.updateUs ?? 0]),
      'paint_screen_including_bridge': summarizeMicros([for (final p in phases) p?.paintUs ?? 0]),
      'sync_screen_bridge_including_raster': summarizeMicros([for (final p in phases) p?.screenUs ?? 0]),
      'engine_ui': summarizeMicros([for (final f in frames) f.buildDuration.inMicroseconds]),
      'engine_raster': summarizeMicros([for (final f in frames) f.rasterDuration.inMicroseconds]),
    })}');
  }
}
