import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart' show VelloGlCollector;
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show kProfileMode;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'canvas_core_benchmark.dart';
import 'stroke_replay.dart';

const _enabled = bool.fromEnvironment('INK_CAPACITY');
typedef _Row = Map<String, Object?>;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test('only an initially unfocused Linux window with frames enabled can replay inactive', () {
    final replay = _Lifecycle(AppLifecycleState.inactive, linux: true, framesEnabled: true);
    replay.verify();
    replay.didChangeAppLifecycleState(AppLifecycleState.resumed);
    replay.verify();
    replay.didChangeAppLifecycleState(AppLifecycleState.inactive);
    replay.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(replay.verify, throwsStateError);
    for (final blocked in [
      _Lifecycle(AppLifecycleState.inactive, linux: false, framesEnabled: true),
      _Lifecycle(AppLifecycleState.inactive, linux: true, framesEnabled: false),
      _Lifecycle(AppLifecycleState.hidden, linux: true, framesEnabled: true),
    ]) {
      expect(blocked.verify, throwsStateError);
    }
  }, skip: !_enabled);

  test('timing gaps preserve sample order and independent draw coverage', () {
    final report = _window({}, 500, 'active', [
      {'timing_status': 'matched', 'cutoff_to_handoff_us': 42, 'draw_us': 7},
      {'timing_status': 'ambiguous', 'draw_us': 9},
      {'timing_status': 'unmatched', 'draw_us': 3},
      {'timing_status': 'matched', 'cutoff_to_handoff_us': 18, 'draw_us': 5},
    ]);
    expect(report['samples_us'], [42, 18]);
    expect(report['draw_us'], [7, 9, 3, 5]);
    expect(report['missing_indices'], [1, 2]);
    expect(report['matched'], 2);
    expect(report['ambiguous'], 1);
    expect(report['unmatched'], 1);
    expect(report['verdict'], 'insufficient_data');
  }, skip: !_enabled);

  testWidgets('profile four stylus durations at fixed scene size', (tester) async {
    expect(kProfileMode, isTrue);
    const count = int.fromEnvironment('CANVAS_COUNT', defaultValue: handwritingCount);
    const repeat = int.fromEnvironment('INK_REPEAT', defaultValue: 1);
    expect(count, handwritingCount);
    expect(repeat, isPositive);
    final renderer = RendererPolicy.fromEnvironment();
    expect(renderer.modeName, 'vello_direct');
    await RustLib.init();
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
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
    _Lifecycle? lifecycle;
    try {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
      final size = tester.getSize(canvas);
      final origin = tester.getTopLeft(canvas);
      final toolbar = find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first;
      final clip = Rect.fromLTRB(0, tester.getBottomLeft(toolbar).dy - origin.dy, size.width, size.height);
      final ratio = tester.view.devicePixelRatio;
      final hz = tester.view.display.refreshRate;
      final cadence = replayInterval;
      final measured = <_Row>[];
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
        if (lifecycle == null) {
          lifecycle = _Lifecycle(binding.lifecycleState, linux: Platform.isLinux, framesEnabled: binding.framesEnabled);
          binding.addObserver(lifecycle);
        }
        lifecycle.verify();
        final palette = find.byKey(const ValueKey('floating-palette'));
        final bounds = replayBounds(clip, palette.evaluate().isEmpty ? null : tester.getRect(palette).shift(-origin));
        for (var action = 0; action < (warm ? 3 : replayActions); action++) {
          final points = replayStroke(fixtureSeed, bounds, action);
          final before = audit.committedPoints;
          final pacer = ReplayPacer();
          TestGesture? gesture;
          var lifted = false;
          var outlineValues = 0;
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
              await tester.pump();
              lifecycle.verify();
              if (tester.getSize(canvas) != size || tester.getTopLeft(canvas) != origin ||
                  tester.view.devicePixelRatio != ratio || tester.view.display.refreshRate != hz) {
                throw StateError('Viewport or refresh changed during stroke $action sample $i');
              }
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
                expect(audit.committedPoints - before, outlineValues);
              } else {
                outlineValues = mesh.outlinePoints.length;
                if (outlineValues == 0 || mesh.outlineCounts.isEmpty || frame.activeTransform == null) {
                  throw StateError('Missing active ink at stroke $action sample $i');
                }
              }
              if (warm) continue;
              final presenter = paint.presenter as FlutterPresenter;
              final row = rows.single;
              recordPenEvidence(row, records.lines.skip(start), frame);
              row['composition'] = presenter.lastCompositionPath.name;
              row['texture'] = presenter.vello?.coversCommittedWithTexture == true;
              row['current_frame'] = identical(paint.presentedFrame, frame);
              measured.add(row);
            }
          } finally {
            if (!lifted) await gesture?.cancel();
          }
        }
      }
      await records.drainTimings(pump: (delay) async {
        await tester.runAsync(() => Future<void>.delayed(delay));
        await tester.pump();
      });
      lifecycle!.verify();
      final groups = replayGroups(measured, fixtureSeed);
      expect(core.debugSessionStats().strokeCount, BigInt.from(count + replayActions));
      final common = <String, Object?>{
        'workload': 'ink',
        'backend': renderer.modeName,
        'direct_mode': renderer.directMode.name,
        'seeded_strokes': count,
        'replay_hz': replayHz,
        'replay_seed': fixtureSeed,
        'replay_clock': 'synthetic',
        'signature': signature!.toRadixString(16),
        'selected': 0,
        'repeat': repeat,
        'width': size.width, 'height': size.height, 'dpr': ratio,
        'refresh_hz': hz > 0 ? hz : null, 'cadence_us': cadence.inMicroseconds,
        'initial_lifecycle': lifecycle.initial?.name,
        'prediction': measured.first['prediction'],
      };
      final report = <_Row>[];
      for (final entry in groups.entries) {
        final group = entry.value;
        final metadata = {
          ...common,
          ...group.contact,
          'duration': entry.key,
          'strokes': group.release.length,
          'stroke_matched': group.active.where(_matched).length,
        };
        report.add(_window(metadata, group.active.length, 'active', group.active));
        report.add(_window(metadata, group.active.length, 'lift', group.release));
      }
      binding.reportData = {'ink_capacity': report};
      for (final row in report) {
        stdout.writeln('CAPACITY ${jsonEncode(row)}');
      }
      for (final row in report) {
        expect(row['matched'], row['expected']);
        expect(row['current_frames'], row['expected']);
      }
    } finally {
      if (lifecycle != null) binding.removeObserver(lifecycle);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !_enabled, timeout: const Timeout(Duration(minutes: 15)));
}

class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this.initial, {required bool linux, required bool framesEnabled}) {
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

bool _matched(_Row row) => row['timing_status'] == 'matched' &&
    row['cutoff_to_handoff_us'] is int && (row['cutoff_to_handoff_us'] as int) >= 0;

_Row _window(_Row common, int load, String phase, List<_Row> rows) {
  final paths = <String, int>{};
  for (final row in rows) {
    final path = '${row['ink_path']}/${row['composition']}/texture=${row['texture']}';
    paths[path] = (paths[path] ?? 0) + 1;
  }
  final matched = rows.where(_matched).toList();
  final ambiguous = rows.where((row) => row['timing_status'] == 'ambiguous').length;
  return {
    ...common,
    'load': load,
    'phase': phase,
    'measurement': 'cutoff_to_handoff_us',
    'budget_us': 4000,
    'p99_budget_us': 8000,
    'verdict': 'insufficient_data',
    'presentation_measured': false,
    'expected': rows.length,
    'matched': matched.length,
    'ambiguous': ambiguous,
    'unmatched': rows.length - matched.length - ambiguous,
    'missing_indices': [for (var i = 0; i < rows.length; i++) if (!_matched(rows[i])) i],
    'paths': paths,
    'current_frames': rows.where((row) => row['current_frame'] == true).length,
    'samples_us': [for (final row in matched) row['cutoff_to_handoff_us'] as int],
    for (final key in ['input_us', 'core_us', 'draw_us', 'build_us', 'queue_us', 'raster_us'])
      key: [for (final row in rows) row[key]],
  };
}
