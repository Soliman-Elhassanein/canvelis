import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

const _counts = {1000: 105, 5000: 513, 10000: 1050, 25000: 2642, 50000: 5172, 100000: 10419};
const _interval = 16667;
const _steps = 60;
const _transforms = ['move', 'resize', 'reshape', 'rotate'];
const _diagnostics = bool.fromEnvironment('SELECTION_APP_DIAGNOSTICS');
const _flush = bool.fromEnvironment('SELECTION_FLUSH_CLOSES');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('SELECTION_APP_CAPACITY');
  testWidgets('application selection capacity', (tester) async {
    const level = String.fromEnvironment('SELECTION_LOAD');
    final loads = level.isEmpty ? _counts.keys : level.split(',').map(int.parse).toList();
    final repeats = int.parse(const String.fromEnvironment('SELECTION_REPEATS', defaultValue: '1'));
    expect(loads, everyElement(isIn(_counts.keys)));
    expect(loads.toSet(), hasLength(loads.length));
    expect(repeats, inInclusiveRange(1, 5));
    if (_diagnostics) {
      final loss = _lane(1, 'lost', null);
      expect(loss.state, 'new');
      expect(_lane(1, 'lost', loss).state, 'retained');
      expect(_lane(2, 'lost', loss).state, 'new');
      expect(_lane(1, 'lost', _lane(1, null, loss)).state, 'new');
    }
    await RustLib.init();
    Future<void> sweep({required bool cancel, bool proof = false}) async {
      for (final load in loads) {
        for (var repeat = 1; repeat <= repeats; repeat++) {
          try {
            await _trial(tester, load, repeat, cancel: cancel, proof: proof);
          } finally {
            final texture = _flush && canvasFinder.evaluate().length == 1 ? _texture(tester) : null;
            await tester.pumpWidget(const SizedBox.shrink());
            if (_flush) {
              await texture?.flushCloses();
              debugPrintSynchronously('Selection cleanup load=$load repeat=$repeat flushed=${texture != null} cancel=$cancel');
            }
          }
        }
      }
    }
    await sweep(cancel: false);
    final descending = List.generate(60, (i) => 60 - i);
    expect(_statistics(descending), {'count': 60, 'median_us': 30.5, 'p95_us': 57, 'max_us': 60});
    expect(descending.first, 60);
    expect(_statistics(descending.skip(1)), {'count': 59, 'median_us': 30, 'p95_us': 57, 'max_us': 59});
    expect(_statistics([42]), {'count': 1, 'median_us': 42, 'p95_us': 42, 'max_us': 42});
    await sweep(cancel: true);
    if (RendererPolicy.fromEnvironment().directMode != DirectMode.off) {
      await sweep(cancel: false, proof: true);
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 15)));
}

extension SelectionCapacityCompatibility on VelloTexture {
  ({int? target, int generation, int? bound})? get debugFloating => null;
}

typedef _Lane = ({int? target, String? failure, String? state});
typedef _Lanes = ({_Lane main, _Lane floating, int? generation, int? bound});
typedef _Path = ({
  bool exact, bool outdated, String ink, String composition, bool current, bool direct, bool floating, bool shown, String? failure, _Lanes? lanes,
});
typedef _Sample = ({int total, int input, _Path path});

Map<String, num> _statistics(Iterable<int> times) {
  final sorted = times.toList()..sort();
  final n = sorted.length;
  final middle = n ~/ 2;
  return {
    'count': n,
    'median_us': n.isOdd ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2,
    'p95_us': sorted[(95 * n - 1) ~/ 100],
    'max_us': sorted.last,
  };
}

bool _currentDirect(_Path p, {required bool moving}) =>
    p.current && p.direct && p.ink == 'gpuDirect' && p.failure == null && !p.outdated &&
    (moving ? p.shown : p.exact);

int _unverified(List<_Path> paths, bool moving, {bool committed = false}) => paths.indexWhere((p) =>
    (committed && (p.direct || p.ink == 'gpuDirect' || p.ink == 'mixed') && !_currentDirect(p, moving: false)) ||
    !p.current || p.ink == 'unknown' || (p.ink == 'gpuDirect' && (!p.direct || (moving && !p.shown))));

String _backend(List<_Path> paths, int unverified) {
  if (unverified >= 0) return 'app_unverified';
  final inks = paths.map((p) => p.ink).toSet();
  return inks.length == 1 ? 'app_${inks.single}' : 'app_varied';
}

_Lane _lane(int? target, String? failure, _Lane? previous) {
  final retained = previous?.target == target && previous?.failure == failure;
  return (target: target, failure: failure, state: failure == null ? null : retained ? 'retained' : 'new');
}

_Lanes? _lanes(VelloTexture? texture, _Lanes? previous) {
  final floating = texture?.debugFloating;
  if (texture == null) return null;
  return (
    main: _lane(texture.targetId, texture.failure, previous?.main),
    floating: _lane(floating?.target, texture.floatingFailure, previous?.floating),
    generation: floating?.generation,
    bound: floating?.bound,
  );
}

Map<String, Object?> _describeLane(_Lane lane) => {
  'target': lane.target,
  'failure': lane.failure,
  'failure_state': lane.state,
};

Map<String, Object?> _describe(_Path path) => {
  'exact_covering': path.exact,
  'outdated': path.outdated,
  'ink': path.ink,
  'composition': path.composition,
  'current_frame': path.current,
  'direct_used': path.direct,
  'covers_floating': path.floating,
  'shows_floating': path.shown,
  'failure': path.failure,
  if (path.lanes case final lanes?) ...{
    'main': _describeLane(lanes.main),
    'floating': {
      ..._describeLane(lanes.floating),
      'generation': lanes.generation,
      'bound_generation': lanes.bound,
    },
  },
};

VelloTexture? _texture(WidgetTester tester) {
  final tiles = (canvasPainter(tester).presenter as FlutterPresenter).vello;
  return tiles is DirectVelloTiles ? tiles.texture : null;
}

_Path _path(WidgetTester tester, _Lanes? previous) {
  final painter = canvasPainter(tester);
  final pictures = painter.presenter as FlutterPresenter;
  final tiles = pictures.vello;
  final texture = tiles is DirectVelloTiles ? tiles.texture : null;
  return (
    exact: texture?.exactCovering ?? false,
    outdated: texture?.outdated ?? false,
    ink: pictures.lastInkPath.name,
    composition: pictures.lastCompositionPath.name,
    current: identical(pictures.screenFrame, painter.frame),
    direct: tiles is DirectVelloTiles && tiles.usedInLastPaint,
    floating: texture?.coversFloating ?? false,
    shown: texture?.showsFloating ?? false,
    failure: texture?.floatingFailure ?? texture?.failure,
    lanes: _diagnostics ? _lanes(texture, previous) : null,
  );
}

Future<void> _trial(WidgetTester tester, int load, int repeat, {required bool cancel, required bool proof}) async {
  const size = Size(1440, 900);
  final samples = <String, List<_Sample>>{};
  _Lanes? previous;
  _Path capture() {
    final path = _path(tester, previous);
    previous = path.lanes;
    return path;
  }

  final clock = Stopwatch()..start();
  core.loadScene(seed: BigInt.zero, strokes: load);
  final mount = Stopwatch()..start();
  await tester.pumpWidget(appAt(size));
  final initial = mount.elapsedMicroseconds;
  final pictures = canvasPainter(tester).presenter as FlutterPresenter;
  samples['initial'] = [(total: initial, input: 0, path: capture())];
  await tester.pump();
  await tapDockTool(tester, 'Select');
  await tester.pump();
  core.setSelectMode(mode: core.SelectMode.rectangle);
  await settle(tester);
  await pumpUntil(tester, () => pictures.settled(canvasPainter(tester).frame), waitingFor: 'warm selection scene');
  final warm = capture();
  final canvas = tester.getRect(canvasFinder);
  final view = ui.PlatformDispatcher.instance.view(id: tester.view.viewId)!;
  final surface = view.physicalSize;
  expect(tester.view.physicalSize, surface);
  expect(canvas.size, size);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));

  final evidence = <String, Object?>{};
  Future<void> firstCurrent(String phase, Stopwatch watch, _Sample first) async {
    final moving = phase == 'move_first_move';
    var path = first.path;
    var pumps = 0;
    var elapsed = first.total;
    while (!_currentDirect(path, moving: moving)) {
      if (watch.elapsed >= const Duration(seconds: 20)) {
        fail('No current direct texture for $load/$repeat/$phase: ${_describe(path)}');
      }
      await tester.pump();
      elapsed = watch.elapsedMicroseconds;
      pumps++;
      path = capture();
    }
    evidence[phase] = {
      'first_pump_us': first.total,
      'first_path': _describe(first.path),
      'first_current_us': elapsed,
      'extra_pumps': pumps,
      'current_path': _describe(path),
    };
  }

  Future<void> step(String phase, Future<void> Function() input) async {
    if (clock.elapsed >= const Duration(minutes: 2)) fail('Timed out at $load/$repeat/$phase');
    final measureCurrent = proof && (phase == 'move_first_move' || phase == 'recolor' || phase == 'undo');
    final before = measureCurrent ? canvasPainter(tester).frame : null;
    final watch = Stopwatch()..start();
    await input();
    final dispatch = watch.elapsedMicroseconds;
    await tester.pump();
    final total = watch.elapsedMicroseconds;
    final sample = (total: total, input: dispatch, path: capture());
    (samples[phase] ??= []).add(sample);
    if (before != null) {
      expect(identical(before, canvasPainter(tester).frame), isFalse, reason: phase);
      await firstCurrent(phase, watch, sample);
    }
  }

  Future<TestGesture> start(String phase, Offset at) async {
    late TestGesture gesture;
    await step(phase, () async {
      gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    });
    return gesture;
  }

  final center = canvas.center;
  final box = await start('box_down', center.translate(-126, -126));
  await step('box_move', () => box.moveTo(center.translate(126, 126)));
  await step('box', box.up);
  final selected = core.selectionCount();
  expect(selected, _counts[load]);

  core.SelectionOut selection() => canvasPainter(tester).frame.selection!;
  Rect bounds() {
    final [left, top, right, bottom] = selection().bounds;
    return Rect.fromLTRB(left, top, right, bottom).shift(canvas.topLeft);
  }

  Offset corner(String name) => tester.getCenter(find.byKey(ValueKey('selection-$name')));
  Future<Uint8List> save() => core.saveDocument(canvasId: Uint8List(16));
  late final Uint8List original;
  late final core.DebugSessionStats baseline;
  if (cancel) {
    original = await save();
    baseline = core.debugSessionStats();
  }
  Future<void> drag(String name, Offset from, Offset delta, void Function(core.SelectionOut) check) async {
    final before = bounds();
    final verifyMove = proof && name == 'move';
    final ratio = view.devicePixelRatio;
    final source = verifyMove ? await screenPixels(ratio) : null;
    final gesture = await start('${name}_grab', from);
    for (var i = 1; i <= _steps; i++) {
      final target = from + delta * i.toDouble();
      final time = Duration(microseconds: i * _interval);
      final poses = verifyMove ? _texture(tester)!.floatingPoses : 0;
      await step(i == 1 ? '${name}_first_move' : name, () => gesture.moveTo(target, timeStamp: time));
      if (verifyMove) {
        expect(_texture(tester)!.floatingPoses, greaterThan(poses), reason: 'move pose $i');
        if (i > 1) expect(_currentDirect(samples[name]!.last.path, moving: true), isTrue, reason: 'move $i');
      }
      final held = selection();
      expect(held.hasInk, isTrue, reason: '$name $i');
      expect(held.pivot, hasLength(2), reason: '$name $i');
      if (name == 'move') expect(held.moved, orderedEquals([2 * i, i]));
    }
    check(selection());
    if (source != null) {
      final moved = await screenPixels(ratio);
      final width = (size.width * ratio).ceil();
      final dx = (120 * ratio).round(), dy = (60 * ratio).round();
      final origin = center - canvas.topLeft;
      var translatedGap = 0, stationaryGap = 0;
      for (var y = ((origin.dy - 90) * ratio).ceil(); y < (origin.dy + 30) * ratio; y++) {
        for (var x = ((origin.dx - 90) * ratio).ceil(); x < (origin.dx - 30) * ratio; x++) {
          final at = 4 * (y * width + x);
          final target = at + 4 * (dy * width + dx);
          final pixel = moved.getUint32(target);
          translatedGap += channelGap(pixel, source.getUint32(at));
          stationaryGap += channelGap(pixel, source.getUint32(target));
        }
      }
      expect(translatedGap, lessThan(stationaryGap), reason: 'Ink must follow the 120 x 60 drag');
      evidence['move_pixels'] = {'translated_gap': translatedGap, 'stationary_gap': stationaryGap};
      final steady = samples[name]!;
      expect(steady, hasLength(_steps - 1));
      final paths = steady.map((s) => s.path).toList();
      evidence['move_steady'] = {
        'backend': _backend(paths, _unverified(paths, true)),
        'samples_us': [for (final sample in steady) sample.total],
        ..._statistics(steady.map((s) => s.total)),
      };
    }
    if (cancel) {
      await step('${name}_cancel', () => gesture.cancel(timeStamp: const Duration(microseconds: (_steps + 1) * _interval)));
      expect(selection().pivot, isEmpty, reason: name);
      expect(bounds(), before, reason: name);
      expect(core.selectionCount(), selected, reason: name);
      final restored = core.debugSessionStats();
      expect(restored.strokeCount, baseline.strokeCount, reason: name);
      expect(restored.undoLen, baseline.undoLen, reason: name);
      expect(restored.redoLen, baseline.redoLen, reason: name);
      expect(listEquals(await save(), original), isTrue, reason: '$name cancel must restore every byte');
      return;
    }
    await step('${name}_release', () => gesture.up(timeStamp: const Duration(microseconds: (_steps + 1) * _interval)));
    expect(core.selectionCount(), selected, reason: name);
    expect(selection().pivot, isEmpty, reason: name);
    expect(bounds(), isNot(before), reason: name);
  }

  await drag('move', center, const Offset(2, 1), (s) => expect(s.moved, orderedEquals([120, 60])));
  await drag('resize', corner('lowerLeft'), const Offset(-1, 1), (s) => expect(s.scale, greaterThan(1)));
  await drag('reshape', corner('lowerRight'), const Offset(1, 2), (s) {
    expect(s.stretch!.x, greaterThan(1));
    expect(s.stretch!.y, greaterThan(s.stretch!.x));
  });
  await drag('rotate', rotateHandle(bounds()).center, const Offset(3, 3), (s) => expect(s.angle, greaterThan(0)));

  late final policy = RendererPolicy.fromEnvironment();
  late final trialFailure = warm.failure != null || samples.values.expand((phase) => phase).any((s) => s.path.failure != null);
  void summary(String phase, List<_Sample> values, {bool moving = false}) {
    final paths = values.map((s) => s.path).toList();
    final refresh = view.display.refreshRate;
    final row = jsonEncode({
      'workload': 'selection',
      'load': load,
      'selected': selected,
      'repeat': repeat,
      'phase': phase,
      'trial_kind': cancel ? 'cancel' : 'primary',
      'measurement': phase == 'initial' ? 'mount_including_pump_wall_us' : 'input_including_pump_wall_us',
      'display_timing': 'insufficient_data',
      'platform': Platform.operatingSystem,
      'physical_px': [surface.width, surface.height],
      'canvas_logical_px': [canvas.width, canvas.height],
      'dpr': view.devicePixelRatio,
      'reported_refresh_hz': refresh.isFinite && refresh > 0 ? refresh : null,
      'requested': policy.modeName,
      'backend': _backend(paths, _unverified(paths, moving, committed: phase == 'recolor' || phase == 'undo')),
      'ink_paths': paths.map((p) => p.ink).toSet().toList(),
      'composition_paths': paths.map((p) => p.composition).toSet().toList(),
      'failure_observed': paths.any((p) => p.failure != null),
      'trial_failure_observed': trialFailure,
      'flush_closes_requested': _flush,
      if (cancel) 'path': _describe(paths.single),
      ..._statistics(values.map((s) => s.total)),
    });
    debugPrintSynchronously('SELECTION_SUMMARY $row');
  }

  if (cancel) {
    for (final name in _transforms) {
      final phase = '${name}_cancel';
      final values = samples[phase]!;
      expect(values.single.total, isPositive);
      summary(phase, values);
    }
    return;
  }

  final transformed = await save();
  final history = core.debugSessionStats().undoLen;
  await tapDockTool(tester, 'Pen');
  await tester.pump();
  expect(find.text('Selected pen strokes'), findsOneWidget);
  final red = tester.getCenter(find.byTooltip('Red'));
  final area = bounds().intersect(canvas).shift(-canvas.topLeft).deflate(16);
  Future<int> redPixels() async {
    final ratio = view.devicePixelRatio;
    final width = (size.width * ratio).ceil();
    final pixels = await screenPixels(ratio);
    var count = 0;
    for (var y = (area.top * ratio).ceil(); y < (area.bottom * ratio).floor(); y++) {
      for (var x = (area.left * ratio).ceil(); x < (area.right * ratio).floor(); x++) {
        if (pixels.getUint32(4 * (y * width + x)) == 0xd93025ff) count++;
      }
    }
    return count;
  }

  await step('recolor', () => tester.tapAt(red));
  expect(core.selectionCount(), selected);
  expect(core.debugSessionStats().undoLen, history + BigInt.one);
  if (proof) evidence['recolor_red_pixels'] = await redPixels();
  final colored = await core.previewStrokes(bytes: await save(), maxPoints: load * 2);
  expect(colored.ok, isTrue);
  expect(colored.strokes, hasLength(load));
  expect(colored.strokes.where((s) => s.color == 0xFFD93025), hasLength(selected));
  await tapDockTool(tester, 'Pen');
  await tester.pump();
  final undo = tester.getCenter(find.byTooltip('Undo'));
  await step('undo', () => tester.tapAt(undo));
  expect(core.debugSessionStats().undoLen, history);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));
  expect(listEquals(await save(), transformed), isTrue, reason: 'Undo must restore every byte');

  if (proof) {
    evidence['undo_red_pixels'] = await redPixels();
    final row = jsonEncode({
      'load': load,
      'selected': selected,
      'repeat': repeat,
      'requested': policy.modeName,
      'trial_kind': 'direct_replay',
      'measurement': 'input_to_current_pump_wall_us',
      'display_timing': 'insufficient_data',
      ...evidence,
    });
    debugPrintSynchronously('SELECTION_CURRENT $row');
    expect(evidence['recolor_red_pixels'], isPositive);
    expect(evidence['undo_red_pixels'], 0);
    return;
  }

  final phases = [
    'initial', 'box_down', 'box_move', 'box',
    for (final name in _transforms) ...['${name}_grab', '${name}_first_move', name, '${name}_release'],
    'recolor', 'undo',
  ];
  expect(samples.keys, orderedEquals(phases));
  final expected = policy.directMode != DirectMode.off
      ? 'gpuDirect'
      : policy.readbackPreferGpu ? 'gpuReadback' : 'cpuReadback';
  for (final MapEntry(:key, :value) in samples.entries) {
    expect(value, hasLength(_transforms.contains(key) ? _steps - 1 : 1), reason: key);
    expect(value.map((s) => s.total), everyElement(isPositive), reason: key);
    final paths = value.map((s) => s.path).toList();
    final moving = _transforms.contains(key) || key.endsWith('_first_move');
    bool changedInk(_Path p) => p.ink != 'unknown' && p.ink != expected;
    final fallback = paths.indexWhere((p) => changedInk(p) || p.failure != null);
    final pathFallback = paths.indexWhere(changedInk);
    final unverified = _unverified(paths, moving, committed: key == 'recolor' || key == 'undo');
    final row = jsonEncode({
      'workload': 'selection',
      'backend': _backend(paths, unverified),
      'requested': policy.modeName,
      if (_diagnostics || _flush) 'flush_closes_requested': _flush,
      if (_diagnostics) 'diagnostics': true,
      'warm_path': _describe(warm),
      'path_changes': {
        for (final (i, path) in paths.indexed)
          if (i == 0 || paths[i - 1] != path) '$i': _describe(path),
      },
      'first_fallback_index': fallback < 0 ? null : fallback,
      if (_diagnostics) 'first_ink_fallback_index': pathFallback < 0 ? null : pathFallback,
      'first_unverified_index': unverified < 0 ? null : unverified,
      'measurement': key == 'initial' ? 'mount_including_pump_wall_us' : 'input_including_pump_wall_us',
      'display_timing': 'insufficient_data',
      'load': load,
      'selected': selected,
      'repeat': repeat,
      'phase': key,
      'budget_us': switch (key) {
        'box' => 100000,
        'recolor' => 200000,
        _ => _interval,
      },
      'samples_us': [for (final s in value) s.total],
      'input_us': [for (final s in value) s.input],
      'pump_us': [for (final s in value) s.total - s.input],
    });
    debugPrintSynchronously('CAPACITY $row');
    summary(_transforms.contains(key) ? '${key}_steady' : key, value, moving: moving);
    if (_transforms.contains(key)) {
      final motion = [...samples['${key}_first_move']!, ...value];
      expect(motion, hasLength(_steps));
      summary('${key}_motion', motion, moving: true);
    }
  }
}
