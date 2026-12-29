import 'dart:convert';
import 'dart:io' show Platform, stdout;
import 'dart:math' as math;
import 'dart:typed_data' show Uint32List;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_texture.dart' show VelloGlCollector;
import 'package:canvelis/canvas/render/vello_tiles.dart' show VelloInk;
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show kProfileMode;
import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart' show WireSyncRust2DartSse;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'canvas_core_benchmark.dart';
import 'live_stroke_bands.dart';
import 'stroke_replay.dart';
import 'vello_benchmark_metrics.dart' show summarizeMicros;

class _ReplayLifecycle with WidgetsBindingObserver {
  _ReplayLifecycle(this.initial, {required bool linux, required bool framesEnabled}) {
    if (initial case final state?) {
      if (linux && framesEnabled && state == AppLifecycleState.inactive) return;
      didChangeAppLifecycleState(state);
    }
  }

  final AppLifecycleState? initial;
  AppLifecycleState? _interruption;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _interruption ??= state;
  }

  void verify() {
    if (_interruption case final state?) throw StateError('Stroke replay interrupted by $state');
  }
}

class _Probe extends BaseHandler {
  _Sample? current;

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final sample = current;
    final name = task.constMeta.debugName;
    if (sample == null || (name != 'frame' && name != 'vello_screen_runs')) {
      return super.executeSync(task);
    }
    final phase = name == 'frame' ? 'frame' : 'screen';
    final clock = Stopwatch();
    late int returned;
    late int bytes;
    final traced = SyncTask<S, E, W>(
      callFfi: () {
        final wire = task.callFfi();
        returned = clock.elapsedMicroseconds;
        bytes = wire is WireSyncRust2DartSse ? wire.len : -1;
        return wire;
      },
      codec: task.codec,
      constMeta: task.constMeta,
      argValues: task.argValues,
      apiImpl: task.apiImpl,
    );
    clock.start();
    final result = super.executeSync(traced);
    final total = clock.elapsedMicroseconds;
    if (bytes < 0) throw StateError('Unexpected reply format for $name');
    sample.add('${phase}_calls', 1);
    sample.add('${phase}_encode_and_native_us', returned);
    sample.add('${phase}_decode_and_free_us', total - returned);
    sample.add('${phase}_reply_wire_bytes', bytes);
    if (phase == 'screen') {
      final args = task.argMap;
      final words = (args['words'] as List<int>).length;
      final values = (args['values'] as List<double>).length;
      final points = (args['points'] as List<double>).length;
      final counts = (args['counts'] as List<int>).length;
      final payload = 4 * (words + points + counts) + 8 * values;
      sample.add('screen_bridge_us', total);
      sample.add('screen_array_bytes', payload);
      sample.add('screen_request_estimated_bytes', payload + 2 * 2 + 4 * 4);
      sample.add('screen_points', points ~/ 2);
      sample.add('screen_contours', counts);
      sample.add('screen_tile_pixels', (args['width'] as int) * (args['height'] as int));
      if (result is Uint32List) {
        sample.add('run_bytes', result.lengthInBytes);
        sample.add('runs', result.length ~/ 4);
        sample.batches.add(result);
      } else {
        sample.add('refusals', 1);
      }
    }
    return result;
  }
}

class _Sample {
  final batches = <Uint32List>[];
  final metrics = <String, int>{
    'screen_calls': 0, 'screen_bridge_us': 0, 'screen_array_bytes': 0,
    'screen_request_estimated_bytes': 0, 'screen_points': 0, 'screen_contours': 0,
    'screen_tile_pixels': 0, 'screen_reply_wire_bytes': 0, 'run_bytes': 0, 'runs': 0,
    'screen_encode_and_native_us': 0, 'screen_decode_and_free_us': 0, 'refusals': 0,
  };

  void add(String key, int value) => metrics[key] = (metrics[key] ?? 0) + value;

  void replay(core.FrameOut frame, Size size, double ratio) {
    final t = frame.activeTransform!;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    try {
      final style = frame.activeStyle;
      final clock = Stopwatch()..start();
      final ink = VelloInk.of(frame.activeMesh, style == null ? null : [style], frame: true)!;
      ScreenInk(size, ratio).add(canvas, ink,
        (a: t.scale, b: 0, c: 0, d: t.scale, x: t.translateX, y: t.translateY));
      metrics['probe_live_prepare_us'] = clock.elapsedMicroseconds;
      if (batches.isEmpty) return;
      clock.reset();
      for (final batch in batches) {
        ScreenInk.drawRuns(canvas, batch, 0, 0, ui.BlendMode.srcOver, ratio);
      }
      metrics['probe_run_record_us'] = clock.elapsedMicroseconds;
    } finally {
      recorder.endRecording().dispose();
    }
  }
}

typedef _Row = Map<String, Object?>;

_Row _summary(List<_Row> rows) {
  final paths = <String, int>{};
  final values = <String, List<int>>{};
  for (final row in rows) {
    final path = '${row['ink_path']}/${row['composition']}/texture=${row['texture']}/calls=${row['screen_calls']}';
    paths[path] = (paths[path] ?? 0) + 1;
    for (final entry in row.entries) {
      if (entry.key.endsWith('_start_us') || entry.key.endsWith('_finish_us') ||
          const {'vsync_us', 'cutoff_us', 'frame_id', 'samples'}.contains(entry.key)) {
        continue;
      }
      if (entry.value case final int n) values.putIfAbsent(entry.key, () => []).add(n);
    }
  }
  return {
    'samples': rows.length,
    'paths': paths,
    'matched': rows.where((row) => row['timing_status'] == 'matched').length,
    'current_frames': rows.where((row) => row['current_frame'] == true).length,
    'frames_with_runs': rows.where((row) => row['runs'] != 0).length,
    for (final entry in values.entries)
      entry.key: _stats(entry.value),
  };
}

_Row _stats(List<int> values) {
  final stats = summarizeMicros(values);
  return {'n': values.length, 'p50': stats['p50_us'], 'p95': stats['p95_us'], 'p99': stats['p99_us']};
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final probe = _Probe();
  setUpAll(() => RustLib.init(handler: probe));

  if (compareLiveBands) {
    test('row pictures preserve changed coverage, erased bands and repeated runs', () async {
      Uint32List runs(int color, {bool middle = true}) => Uint32List.fromList([
        1, 11, 0, 0xff112233,
        3, 9, 31, 0x80776655,
        if (middle) ...[1, 7, 32, color],
        5, 13, 65, 0x40cc9922,
      ]);
      final result = await compareBands([
        runs(0xff112233),
        runs(0x80112233),
        runs(0x80112233),
        runs(0, middle: false),
        Uint32List(0),
        runs(0xff112233),
      ], 1.25);
      expect(result.map((row) => row['reused_runs']), [0, 3, 4, 3, 0, 0]);
    });
  }

  test('unfocused Linux startup permits replay but a later interruption invalidates it', () {
    final replay = _ReplayLifecycle(AppLifecycleState.inactive, linux: true, framesEnabled: true);
    replay.verify();
    replay.didChangeAppLifecycleState(AppLifecycleState.resumed);
    replay.verify();
    replay.didChangeAppLifecycleState(AppLifecycleState.inactive);
    replay.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(replay.verify, throwsStateError);
    for (final blocked in [
      _ReplayLifecycle(AppLifecycleState.inactive, linux: false, framesEnabled: true),
      _ReplayLifecycle(AppLifecycleState.inactive, linux: true, framesEnabled: false),
      _ReplayLifecycle(AppLifecycleState.hidden, linux: true, framesEnabled: true),
    ]) {
      expect(blocked.verify, throwsStateError);
    }
  });

  testWidgets('long stylus stroke bridge, draw and raster breakdown', (tester) async {
    expect(kProfileMode, isTrue);
    const count = int.fromEnvironment('CANVAS_COUNT', defaultValue: handwritingCount);
    expect(count, handwritingCount);
    final records = RunRecords();
    final canvas = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is CanvasPainter);
    CanvasPainter painter() => tester.widget<CustomPaint>(canvas).painter! as CanvasPainter;
    late VoidCallback rebuild;
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      builder: (_, child) => VelloGlCollector(child: child ?? const SizedBox.shrink()),
      home: StatefulBuilder(builder: (_, setState) {
        rebuild = () => setState(() {});
        return CanvasScreen(inkLayer: false, records: records);
      }),
    ));
    final measured = <_Row>[];
    final captures = {'first_500': <Uint32List>[], 'last_500_active': <Uint32List>[]};
    var capturedBytes = 0;
    _ReplayLifecycle? lifecycle;
    var reported = false;
    try {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
      final size = tester.getSize(canvas);
      final origin = tester.getTopLeft(canvas);
      final toolbar = find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first;
      final clip = Rect.fromLTRB(0, tester.getBottomLeft(toolbar).dy - origin.dy, size.width, size.height);
      final ratio = tester.view.devicePixelRatio;
      final cadence = replayInterval;
      int? signature;
      for (final warm in [true, false]) {
        core.loadScene(seed: BigInt.from(fixtureSeed), strokes: count);
        final center = size.center(Offset.zero);
        core.zoomAt(x: center.dx, y: center.dy, factor: math.min(clip.width / 1100, clip.height / 900));
        core.pan(dx: clip.center.dx - center.dx, dy: clip.center.dy - center.dy);
        core.invalidateTiles();
        final snapshot = core.frame(width: size.width, height: size.height,
          frameIntervalUs: BigInt.from(cadence.inMicroseconds));
        core.invalidateTiles();
        final audit = FixtureAudit(snapshot, clip, count);
        rebuild();
        await tester.pump();
        audit.verifyPrime(painter().frame);
        signature ??= audit.signature;
        expect(audit.signature, signature);
        final palette = find.byKey(const ValueKey('floating-palette'));
        final bounds = replayBounds(clip, palette.evaluate().isEmpty ? null : tester.getRect(palette).shift(-origin));
        if (lifecycle == null) {
          lifecycle = _ReplayLifecycle(binding.lifecycleState, linux: Platform.isLinux, framesEnabled: binding.framesEnabled);
          binding.addObserver(lifecycle);
        }
        lifecycle.verify();
        for (var action = 0; action < (warm ? 3 : minActions); action++) {
          final points = replayStroke(fixtureSeed, bounds, action);
          final extreme = replayDuration(action) == 'extreme';
          final before = audit.committedPoints;
          final pacer = ReplayPacer();
          TestGesture? gesture;
          var lifted = false;
          var active = 0;
          try {
            for (var i = 0; i <= points.length; i++) {
              await pacer.beforeSample(i);
              final start = records.lines.length;
              if (i == 0) {
                gesture = await tester.startGesture(origin + points.first, kind: ui.PointerDeviceKind.stylus);
              } else if (i == points.length) {
                await gesture!.up(timeStamp: replayTime(i));
                lifted = true;
              } else {
                await gesture!.moveTo(origin + points[i], timeStamp: replayTime(i));
              }
              final sample = warm ? null : _Sample();
              probe.current = sample;
              await tester.pump();
              probe.current = null;
              lifecycle.verify();
              final rows = records.lines.skip(start).where((row) => row['kind'] == 'frame').toList();
              requireOneSampleFrame(rows);
              final paint = painter();
              final frame = paint.frame;
              audit.frame(frame, verifyGeometry: lifted);
              final mesh = frame.activeMesh;
              if (lifted) {
                expect(frame.activeLast, isNull);
                expect(mesh.indices, isEmpty);
                expect(mesh.outlinePoints, isEmpty);
                expect(audit.committedPoints - before, active);
              } else {
                active = mesh.outlinePoints.length;
                if (active == 0 || mesh.outlineCounts.isEmpty || frame.activeTransform == null) {
                  throw StateError('Missing active ink at stroke $action sample $i');
                }
              }
              if (sample == null) continue;
              final row = rows.single;
              recordPenEvidence(row, records.lines.skip(start), frame);
              final presenter = paint.presenter as FlutterPresenter;
              if (!lifted && i % 25 == 0) sample.replay(frame, size, ratio);
              row.addAll({
                ...sample.metrics,
                'reused_live_runs': sample.batches.isEmpty ? 0 : presenter.reusedLiveRuns,
                'live_band_bytes': presenter.liveBandBytes,
                'draw_outside_screen_bridge_us': (row['draw_us'] as int) - sample.metrics['screen_bridge_us']!,
                'active_vertices': mesh.vertices.length ~/ 2,
                'active_indices': mesh.indices.length,
                'active_points': mesh.outlinePoints.length ~/ 2,
                'active_contours': mesh.outlineCounts.length,
                'active_mesh_array_bytes': mesh.vertices.lengthInBytes + mesh.indices.lengthInBytes +
                    mesh.outlinePoints.lengthInBytes + mesh.outlineCounts.lengthInBytes,
                'composition': presenter.lastCompositionPath.name,
                'texture': presenter.vello?.coversCommittedWithTexture == true,
                'current_frame': identical(paint.presentedFrame, frame),
              });
              measured.add(row);
              if (compareLiveBands && extreme && !lifted &&
                  ((i >= 500 - 32 && i < 500) || i >= points.length - 32) &&
                  row['current_frame'] == true && row['texture'] == true && row['screen_calls'] == 1 &&
                  sample.batches.length == 1 && sample.batches.single.isNotEmpty) {
                capturedBytes += sample.batches.single.lengthInBytes;
                if (capturedBytes > 64 << 20) throw StateError('Run replay capture exceeds 64 MiB');
                captures[i < 500 ? 'first_500' : 'last_500_active']!.add(sample.batches.single);
              }
            }
          } finally {
            probe.current = null;
            if (!lifted) await gesture?.cancel();
          }
          expect(tester.getSize(canvas), size);
          expect(tester.getTopLeft(canvas), origin);
        }
      }
      await records.drainTimings(pump: (delay) async {
        await tester.runAsync(() => Future<void>.delayed(delay));
        await tester.pump();
      });
      final groups = replayGroups(measured, fixtureSeed);
      final extreme = groups['extreme']!;
      final first = extreme.active.take(500).toList();
      final last = extreme.active.sublist(extreme.active.length - 500);
      final release = extreme.release;
      final report = <String, Object?>{
        'seeded_strokes': count,
        'replay_hz': replayHz,
        'replay_seed': fixtureSeed,
        'replay_clock': 'synthetic',
        'live_run_bands': const bool.fromEnvironment('CANVELIS_LIVE_RUN_BANDS'),
        'initial_lifecycle': lifecycle?.initial?.name,
        'signature': signature!.toRadixString(16),
        'width': size.width, 'height': size.height, 'dpr': ratio, 'cadence_us': cadence.inMicroseconds,
        'renderer': RendererPolicy.fromEnvironment().modeName,
        'prediction': first.first['prediction'],
        'by_duration': {
          for (final entry in groups.entries) entry.key: {
            ...entry.value.contact,
            'active': _summary(entry.value.active),
            'release': _summary(entry.value.release),
          },
        },
        'first_500': _summary(first),
        'last_500_active': _summary(last),
        'last_500_including_release': _summary([...last.skip(1), ...release]),
        'release': _summary(release),
      };
      for (final entry in report.entries) {
        stdout.writeln(jsonEncode({entry.key: entry.value}));
      }
      reported = true;
      binding.reportData = {'live_stroke': report};
      for (final group in groups.values) {
        expect(group.release.every((row) => row['live_band_bytes'] == 0), isTrue);
        expect(group.active.every((row) => row['frame_calls'] == 1), isTrue);
      }
      expect(measured.every((row) => row['timing_status'] == 'matched' &&
          row['cutoff_to_handoff_us'] is int && (row['cutoff_to_handoff_us'] as int) >= 0 &&
          row['raster_us'] != null && row['current_frame'] == true), isTrue);
      expect(first, hasLength(500));
      expect(last, hasLength(500));
      expect(release, hasLength(1));
      expect(release.single['live_band_bytes'], 0);
      if (const bool.fromEnvironment('CANVELIS_LIVE_RUN_BANDS')) {
        expect(last.any((row) => (row['reused_live_runs'] as int) > 0), isTrue);
      }
      for (final group in [first, last]) {
        expect(group.every((row) => row['frame_calls'] == 1), isTrue);
        expect(group.any((row) => row['raster_us'] != null), isTrue);
        expect(group.any((row) => row['current_frame'] == true && (row['runs'] as int) > 0), isTrue);
      }
      if (compareLiveBands) {
        for (final entry in captures.entries) {
          expect(entry.value.length, greaterThan(1), reason: entry.key);
          final pairs = (await tester.runAsync(() => compareBands(entry.value, ratio)))!;
          final key = 'offscreen_bands_${entry.key}';
          report[key] = {
            'exact_pairs': pairs.length,
            for (final metric in pairs.first.keys) metric: _stats([for (final pair in pairs) pair[metric]!]),
          };
          stdout.writeln(jsonEncode({key: report[key]}));
        }
      }
    } finally {
      if (lifecycle != null) binding.removeObserver(lifecycle);
      if (!reported) {
        stdout.writeln(jsonEncode({
          'incomplete_live_stroke': count,
          'initial_lifecycle': lifecycle?.initial?.name,
          'frames': records.totalFrames,
          'measured': _summary(measured),
        }));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
