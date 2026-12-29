import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Transform;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'canvas_core_benchmark.dart';
import 'heavy_benchmark.dart';
import 'heavy_metrics.dart';
import 'heavy_scene.dart';
import 'stroke_replay.dart';
import 'vello_benchmark_metrics.dart';
import 'vello_mixed_benchmark.dart';
import 'vello_perf_focus_benchmark.dart';

final _rendererPolicy = RendererPolicy.fromEnvironment();
const _velloDirectDefine = String.fromEnvironment('CANVELIS_VELLO_DIRECT');
const _velloGpu = bool.fromEnvironment('CANVELIS_VELLO_GPU', defaultValue: true);
const _velloCompose = bool.fromEnvironment('CANVELIS_VELLO_COMPOSE', defaultValue: true);

String? _setting(String name, String defined) => Platform.environment[name] ?? (defined.isEmpty ? null : defined);

String _rendererMode() => _rendererPolicy.modeName;

Map<String, int?> _linuxMemory() {
  if (!Platform.isLinux) return const {};
  int? parseKb(String content, String key) {
    final m = RegExp('^$key:\\s+(\\d+)\\s+kB', multiLine: true).firstMatch(content);
    return m == null ? null : int.parse(m.group(1)!) * 1024;
  }

  final out = <String, int?>{};
  try {
    final status = File('/proc/self/status').readAsStringSync();
    out['vm_rss_bytes'] = parseKb(status, 'VmRSS');
    out['vm_hwm_bytes'] = parseKb(status, 'VmHWM');
    out['vm_size_bytes'] = parseKb(status, 'VmSize');
  } catch (_) {}
  try {
    final meminfo = File('/proc/meminfo').readAsStringSync();
    out['mem_available_bytes'] = parseKb(meminfo, 'MemAvailable');
  } catch (_) {}
  return out;
}

class _BenchWindow implements MixedBenchHost {
  _BenchWindow(this.tester, this.records, {this.canvasSize});

  final WidgetTester tester;
  final RunRecords records;
  final Size? canvasSize;

  final canvasFinder = find.byWidgetPredicate(
    (w) => w is CustomPaint && w.painter is CanvasPainter,
  );

  @override
  late Size size;
  @override
  late Offset origin;
  @override
  late Rect clip;
  @override
  late double refreshHz;
  @override
  late Duration cadence;
  late VoidCallback _rebuild;

  @override
  void rebuild() => _rebuild();

  @override
  Future<void> teardown() async {
    await direct?.texture?.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  @override
  CanvasPainter get painter =>
      tester.widget<CustomPaint>(canvasFinder).painter! as CanvasPainter;

  @override
  FlutterPresenter get pictures => painter.presenter as FlutterPresenter;

  VelloTiles? get vello => pictures.vello;

  DirectVelloTiles? get direct =>
      vello is DirectVelloTiles ? vello! as DirectVelloTiles : null;

  @override
  String? get adapter => direct?.texture?.adapter;

  @override
  String get actualInkPath => pictures.lastInkPath.name;

  @override
  String get actualCompositionPath => pictures.lastCompositionPath.name;

  @override
  Future<void> open() async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final screen = StatefulBuilder(
      builder: (context, setState) {
        _rebuild = () => setState(() {});
        return CanvasScreen(inkLayer: false, records: records);
      },
    );
    final pinned = canvasSize;
    await tester.pumpWidget(MaterialApp(
      home: pinned == null
          ? screen
          : Align(
              alignment: Alignment.topLeft,
              child: SizedBox.fromSize(size: pinned, child: screen),
            ),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
    await tester.pump();
    _readGeometry();
    refreshHz = tester.view.display.refreshRate > 0 ? tester.view.display.refreshRate : 60.0;
    cadence = Duration(microseconds: (1000000 / refreshHz).round());
  }

  void _readGeometry() {
    size = tester.getSize(canvasFinder);
    origin = tester.getTopLeft(canvasFinder);
    final toolbar = find.descendant(
      of: find.byType(CanvasTopBar),
      matching: find.byType(Material),
    );
    final top = toolbar.evaluate().isEmpty
        ? 0.0
        : tester.getBottomLeft(toolbar.first).dy - origin.dy;
    clip = Rect.fromLTRB(0, top, size.width, size.height);
  }

  @override
  Future<void> settleVello({Duration maxWait = const Duration(seconds: 6)}) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < maxWait) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
      final d = direct;
      if (d != null) {
        if (d.usedInLastPaint && (d.texture?.exactCovering ?? false)) break;
        if (d.texture?.failure != null && _velloDirectDefine != 'force') break;
      } else if (vello case final v?) {
        if (v.ready > 0 && !v.moving && v.debugPending == 0) break;
      } else {
        break;
      }
    }
    await tester.pump();
  }

  @override
  Future<Map<String, Object?>> prime(int strokes, {bool settle = true}) async {
    final loadWatch = Stopwatch()..start();
    core.loadScene(seed: BigInt.from(fixtureSeed), strokes: strokes);
    final center = size.center(Offset.zero);
    core.zoomAt(
      x: center.dx,
      y: center.dy,
      factor: math.min(clip.width / 1100, clip.height / 900),
    );
    core.pan(dx: clip.center.dx - center.dx, dy: clip.center.dy - center.dy);
    final loadUs = loadWatch.elapsedMicroseconds;

    final firstWatch = Stopwatch()..start();
    _rebuild();
    await tester.pump();
    final firstFrameUs = firstWatch.elapsedMicroseconds;
    final firstInkPath = actualInkPath;
    final firstCompPath = actualCompositionPath;

    final settleWatch = Stopwatch()..start();
    if (settle) await settleVello();
    final settleUs = settleWatch.elapsedMicroseconds;

    return {
      'strokes': strokes,
      'cold_load_us': loadUs,
      'cold_first_frame_us': firstFrameUs,
      'cold_first_frame_ink_path': firstInkPath,
      'cold_first_frame_composition_path': firstCompPath,
      'vello_settle_us': settleUs,
      'settled_ink_path': actualInkPath,
      'settled_composition_path': actualCompositionPath,
      'settled_exact_direct': direct?.texture?.exactCovering ?? false,
      'adapter': adapter,
      'memory': _linuxMemory(),
    };
  }

  @override
  Future<Map<String, Object?>> measureStep(
    Future<void> Function() action, {
    required List<Map<String, Object?>> collected,
    bool realDelay = true,
  }) async {
    if (realDelay) {
      await tester.runAsync(() => Future<void>.delayed(cadence));
    }
    final start = records.lines.length;
    await action();
    await tester.pump(cadence);
    final inkPath = actualInkPath;
    final compPath = actualCompositionPath;
    final directUsed = direct?.usedInLastPaint ?? false;
    final directExact = direct?.texture?.exactCovering ?? false;
    final visibleTiles = painter.frame.tiles.length;
    var changedMeshTiles = 0;
    var changedMeshBytes = 0;
    for (final t in painter.frame.tiles) {
      final m = t.changedMesh;
      if (m != null) {
        changedMeshTiles++;
        changedMeshBytes += m.vertices.lengthInBytes +
            m.indices.lengthInBytes +
            m.outlinePoints.lengthInBytes +
            m.outlineCounts.lengthInBytes;
      }
    }
    final stepFrames = records.lines
        .skip(start)
        .where((row) => row['kind'] == 'frame')
        .toList();
    for (final f in stepFrames) {
      f['actual_ink_path'] = inkPath;
      f['composition_path'] = compPath;
      f['direct_used'] = directUsed;
      f['direct_exact'] = directExact;
      f['visible_tiles'] = visibleTiles;
      f['changed_mesh_tiles'] = changedMeshTiles;
      f['changed_mesh_bytes'] = changedMeshBytes;
      collected.add(f);
    }
    return {
      'frames': stepFrames.length,
      'actual_ink_path': inkPath,
      'composition_path': compPath,
      'direct_used': directUsed,
    };
  }

  @override
  Future<void> drain() async {
    await records.drainTimings(
      timeout: const Duration(seconds: 3),
      pump: (delay) async {
        await tester.runAsync(() => Future<void>.delayed(delay));
        await tester.pump();
      },
    );
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  setUpAll(() => RustLib.init());

  final suite = _setting('CANVELIS_BENCH_SUITE', const String.fromEnvironment('CANVELIS_BENCH_SUITE')) ?? 'full';
  final outPath = _setting('CANVELIS_BENCH_OUT', const String.fromEnvironment('CANVELIS_BENCH_OUT'));
  final rawLogPath = _setting('CANVELIS_BENCH_LOG', const String.fromEnvironment('CANVELIS_BENCH_LOG'));
  final exitWhenDone = _setting('CANVELIS_BENCH_EXIT', const String.fromEnvironment('CANVELIS_BENCH_EXIT')) == '1';
  final soakMinutes = int.tryParse(Platform.environment['CANVELIS_SOAK_MINUTES'] ?? '') ?? 30;

  final report = <String, Object?>{
    'suite': suite,
    'renderer_mode': _rendererMode(),
    'vello_direct_mode': _rendererPolicy.directMode.name,
    'vello_direct_define': _velloDirectDefine,
    'vello_gpu_define': _velloGpu,
    'vello_compose_define': _velloCompose,
    'build_mode': kReleaseMode ? 'release' : (kProfileMode ? 'profile' : 'debug'),
    'timing_source': 'SchedulerBinding.FrameTiming + RunRecords',
    'budget_p95_us': velloStrictP95BudgetUs,
    'timestamp_utc': DateTime.now().toUtc().toIso8601String(),
    'env': {
      'VK_DRIVER_FILES': Platform.environment['VK_DRIVER_FILES'],
      'DRI_PRIME': Platform.environment['DRI_PRIME'],
      '__EGL_VENDOR_LIBRARY_FILENAMES': Platform.environment['__EGL_VENDOR_LIBRARY_FILENAMES'],
    },
    'workloads': <String, Object?>{},
  };

  void writeReport() {
    if (outPath == null || outPath.isEmpty) return;
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(report));
  }

  tearDownAll(() {
    writeReport();
    binding.reportData = report;
    if (exitWhenDone) {
      exit(0);
    }
  });

  if (suite == 'heavy' || suite == 'heavy_check') {
    testWidgets('a heavy canvas is written on, moved and left alone', (tester) async {
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.benchmarkLive;
      final check = suite == 'heavy_check';
      final folder = await Directory(outPath == null ? Directory.systemTemp.path : File(outPath).parent.path).createTemp('heavy-');
      final log = rawLogPath == null ? null : File(rawLogPath).openWrite();
      final bench = HeavyBenchmark(tester, size: check ? HeavySize.small : HeavySize.full, folder: folder, log: log, watchPixels: check);
      report['hardware'] = bench.hardware;
      final workloads = report['workloads']! as Map<String, Object?>;
      try {
        final heavy = workloads['heavy'] = await bench.run(
          whole: check ? HeavyAmounts.check : HeavyAmounts.all,
          leftOut: check ? null : HeavyAmounts.compared,
          onProgress: (soFar) {
            workloads['heavy'] = soFar;
            writeReport();
          },
        );
        heavy['completed'] = true;
        if (check) expect(heavyTroubles(heavy), isEmpty);
      } catch (error, stack) {
        bench.problems.add('$error');
        report['error'] = '$error\n$stack';
        rethrow;
      } finally {
        bench.hardware['software_adapter'] = isSoftwareAdapter(bench.hardware['adapter'] as String?);
        await log?.close();
        await folder.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(hours: 2)));
  }

  if (suite == 'full') {
    testWidgets('vello profile comparison across seeded workloads', (tester) async {
      final workloads = report['workloads']! as Map<String, Object?>;
      final mode = _rendererMode();

      Future<Map<String, Object?>> runPenWorkload(int strokes) async {
        final records = RunRecords();
        final window = _BenchWindow(tester, records);
        final result = <String, Object?>{};
        try {
          await window.open();
          report['hardware'] ??= {
            'refresh_hz': window.refreshHz,
            'device_pixel_ratio': tester.view.devicePixelRatio,
            'logical_size': [window.size.width, window.size.height],
            'physical_size': [
              (window.size.width * tester.view.devicePixelRatio).round(),
              (window.size.height * tester.view.devicePixelRatio).round(),
            ],
          };

          final primeInfo = await window.prime(strokes);
          result['cold_prime'] = primeInfo;
          final adapterName = window.adapter;
          if (adapterName != null) {
            (report['hardware']! as Map<String, Object?>)['adapter'] = adapterName;
            (report['hardware']! as Map<String, Object?>)['software_adapter'] =
                isSoftwareAdapter(adapterName);
          }

          final center = window.origin + window.clip.center;
          final palette = find.byKey(const ValueKey('floating-palette'));
          final bounds = replayBounds(
            window.clip,
            palette.evaluate().isEmpty ? null : tester.getRect(palette).shift(-window.origin),
          );

          core.setTool(tool: core.Tool.draw);
          final drawFrames = <Map<String, Object?>>[];
          var expectedDrawSteps = 0;
          for (var a = 0; strokes == handwritingCount && a < 4; a++) {
            final pts = replayStroke(fixtureSeed, bounds, a);
            final g = await tester.startGesture(window.origin + pts.first,
                kind: PointerDeviceKind.stylus);
            await window.measureStep(() async {}, collected: drawFrames);
            expectedDrawSteps++;
            for (var i = 1; i < pts.length; i++) {
              await window.measureStep(
                () => g.moveTo(window.origin + pts[i], timeStamp: window.cadence * i),
                collected: drawFrames,
              );
              expectedDrawSteps++;
            }
            await window.measureStep(
              () => g.up(timeStamp: window.cadence * pts.length),
              collected: drawFrames,
            );
            expectedDrawSteps++;
          }

          final panColdFrames = <Map<String, Object?>>[];
          final panSteadyFrames = <Map<String, Object?>>[];
          final panGesture = await tester.startGesture(
            center,
            kind: PointerDeviceKind.mouse,
            buttons: kMiddleMouseButton,
          );
          await window.measureStep(() async {}, collected: panColdFrames);
          for (var i = 0; i < 60; i++) {
            final dir = i < 30 ? 1.0 : -1.0;
            final delta = Offset(dir * 3.0, dir * 1.5);
            await window.measureStep(
              () => panGesture.moveBy(delta, timeStamp: window.cadence * (i + 1)),
              collected: i == 0 ? panColdFrames : panSteadyFrames,
            );
          }
          await panGesture.up(timeStamp: window.cadence * 62);
          await tester.pump(window.cadence);

          final zoomColdFrames = <Map<String, Object?>>[];
          final zoomSteadyFrames = <Map<String, Object?>>[];
          for (var i = 0; i < 60; i++) {
            final dy = i < 30 ? -0.5 : 0.5;
            await window.measureStep(
              () async {
                tester.binding.handlePointerEventForSource(
                  PointerScrollEvent(
                    position: center,
                    scrollDelta: Offset(0, dy),
                    timeStamp: window.cadence * (i + 1),
                    viewId: tester.view.viewId,
                    kind: PointerDeviceKind.mouse,
                  ),
                  source: TestBindingEventSource.test,
                );
              },
              collected: i == 0 ? zoomColdFrames : zoomSteadyFrames,
            );
          }

          await window.drain();
          if (strokes == handwritingCount) {
            result['draw'] = scoreVelloOperation(
              drawFrames,
              rendererMode: mode,
              timingSource: 'FrameTiming',
              expectedActionFrames: expectedDrawSteps,
              adapter: adapterName,
            );
          }
          result['pan_cold'] = scoreVelloOperation(
            panColdFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 2,
            adapter: adapterName,
          );
          result['pan'] = scoreVelloOperation(
            panSteadyFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 59,
            adapter: adapterName,
          );
          result['zoom_cold'] = scoreVelloOperation(
            zoomColdFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 1,
            adapter: adapterName,
          );
          result['zoom'] = scoreVelloOperation(
            zoomSteadyFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 59,
            adapter: adapterName,
          );
          result['motion_reject_reasons'] = Map<String, int>.of(
            window.direct?.texture?.motionRejectReasons ?? const {},
          );
          result['memory_end'] = _linuxMemory();
        } finally {
          await window.direct?.texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
        return result;
      }

      Future<Map<String, Object?>> runSelectionDuplicateDrop(int strokes) async {
        final records = RunRecords();
        final window = _BenchWindow(tester, records);
        final result = <String, Object?>{};
        try {
          await window.open();
          await window.prime(strokes);
          final adapterName = window.adapter;
          final c = window.origin + window.clip.center;

          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final selectWatch = Stopwatch()..start();
          final selG = await tester.startGesture(c.translate(-120, -120),
              kind: PointerDeviceKind.mouse);
          await tester.pump(window.cadence);
          await selG.moveTo(c.translate(120, 120), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await selG.up(timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
          final selectUs = selectWatch.elapsedMicroseconds;
          final selected = core.selectionCount();
          result['selected_strokes'] = selected;
          result['select_us'] = selectUs;

          final cloneWatch = Stopwatch()..start();
          core.cloneSelection();
          final coldCloneUs = cloneWatch.elapsedMicroseconds;
          final firstFrameAfterClone = <Map<String, Object?>>[];
          final firstCloneWatch = Stopwatch()..start();
          await window.measureStep(() async => window._rebuild(),
              collected: firstFrameAfterClone);
          final firstCloneWallUs = firstCloneWatch.elapsedMicroseconds;
          result['cold_clone_us'] = coldCloneUs;
          result['first_frame_after_clone_wall_us'] = firstCloneWallUs;

          final moveFrames = <Map<String, Object?>>[];
          final dropFrames = <Map<String, Object?>>[];
          final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
          await window.measureStep(() async {}, collected: moveFrames);
          for (var i = 1; i <= 40; i++) {
            await window.measureStep(
              () => drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * i),
              collected: moveFrames,
            );
          }
          await window.measureStep(
            () => drag.up(timeStamp: window.cadence * 41),
            collected: dropFrames,
          );
          await window.measureStep(() async {}, collected: dropFrames);

          await window.drain();
          result['first_frame_after_clone'] = scoreVelloOperation(
            firstFrameAfterClone,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 1,
            requireDirectDraws: false,
            adapter: adapterName,
          );
          result['selection_move'] = scoreVelloOperation(
            moveFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 41,
            adapter: adapterName,
          );
          result['selection_drop'] = scoreVelloOperation(
            dropFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 2,
            requireDirectDraws: false,
            adapter: adapterName,
          );
          result['motion_reject_reasons'] = Map<String, int>.of(
            window.direct?.texture?.motionRejectReasons ?? const {},
          );
          result['memory_end'] = _linuxMemory();
        } finally {
          await window.direct?.texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
        return result;
      }

      Future<Map<String, Object?>> runSelectionDuplicateDropRepeats(int strokes, {int repeats = 5}) async {
        final records = RunRecords();
        final window = _BenchWindow(tester, records);
        final result = <String, Object?>{};
        final cloneFramesAll = <Map<String, Object?>>[];
        final dropFramesAll = <Map<String, Object?>>[];
        final cloneA2rSamples = <int>[];
        final dropA2rSamples = <int>[];
        final cloneA2cSamples = <int>[];
        final dropA2cSamples = <int>[];
        final cloneQueueSamples = <int>[];
        final dropQueueSamples = <int>[];
        var cloneIneligible = 0;
        var dropIneligible = 0;
        var dropChangedMeshTilesTotal = 0;
        var dropChangedMeshBytesTotal = 0;
        var dropLiftedReusedTotal = 0;
        final cycles = <Map<String, Object?>>[];
        try {
          await window.open();
          await window.prime(strokes);
          final adapterName = window.adapter;
          final c = window.origin + window.clip.center;

          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final selG = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
          await tester.pump(window.cadence);
          await selG.moveTo(c.translate(120, 120), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await selG.up(timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
          final initialSelected = core.selectionCount();
          final baselineTiles = [
            for (final t in window.painter.frame.tiles)
              (t.id, t.transform.scale, t.transform.translateX, t.transform.translateY, t.bounds.toList()),
          ];
          final baselineSelBounds = window.painter.frame.selection?.bounds.toList() ?? const <double>[];
          result['selected_strokes'] = initialSelected;
          result['paced'] = true;

          for (var rep = 0; rep < repeats; rep++) {
            expect(core.selectionCount(), initialSelected);
            await tester.runAsync(() => Future<void>.delayed(window.cadence));
            final cloneDispatchUs = records.nowUs();
            final clonePumpWatch = Stopwatch()..start();
            core.cloneSelection();
            final cloneOpUs = clonePumpWatch.elapsedMicroseconds;
            final cloneTrace = <Map<String, Object?>>[];
            await window.measureStep(() async => window._rebuild(), collected: cloneTrace, realDelay: false);
            final clonePumpWallUs = clonePumpWatch.elapsedMicroseconds;
            var cloneSettleFrames = (cloneTrace.isNotEmpty && cloneTrace.last['direct_exact'] == true) ? 1 : 0;
            for (var s = 1; s < 6 && cloneSettleFrames == 0; s++) {
              await window.measureStep(() async {}, collected: cloneTrace);
              if (cloneTrace.isNotEmpty && cloneTrace.last['direct_exact'] == true) {
                cloneSettleFrames = s + 1;
              }
            }
            if (cloneTrace.isNotEmpty) cloneFramesAll.add(cloneTrace.first);

            final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
            await tester.runAsync(() => Future<void>.delayed(window.cadence));
            await tester.pump(window.cadence);
            for (var i = 1; i <= 10; i++) {
              await tester.runAsync(() => Future<void>.delayed(window.cadence));
              await drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * i);
              await tester.pump(window.cadence);
            }

            await tester.runAsync(() => Future<void>.delayed(window.cadence));
            final reusedBeforeDrop = window.pictures.debugLiftedReused;
            final dropDispatchUs = records.nowUs();
            final dropPumpWatch = Stopwatch()..start();
            final dropTrace = <Map<String, Object?>>[];
            await window.measureStep(
              () => drag.up(timeStamp: window.cadence * 11),
              collected: dropTrace,
              realDelay: false,
            );
            final dropPumpWallUs = dropPumpWatch.elapsedMicroseconds;
            final reusedDelta = window.pictures.debugLiftedReused - reusedBeforeDrop;
            dropLiftedReusedTotal += reusedDelta;
            var dropSettleFrames = (dropTrace.isNotEmpty && dropTrace.last['direct_exact'] == true) ? 1 : 0;
            for (var s = 1; s < 6 && dropSettleFrames == 0; s++) {
              await window.measureStep(() async {}, collected: dropTrace);
              if (dropTrace.isNotEmpty && dropTrace.last['direct_exact'] == true) {
                dropSettleFrames = s + 1;
              }
            }
            if (dropTrace.isNotEmpty) dropFramesAll.add(dropTrace.first);

            await window.drain();
            final cloneFirst = cloneTrace.isNotEmpty ? cloneTrace.first : null;
            final dropFirst = dropTrace.isNotEmpty ? dropTrace.first : null;
            final cloneA2r = matchedActionToRasterUs(cloneFirst, cloneDispatchUs);
            final cloneA2c = matchedActionToCutoffUs(cloneFirst, cloneDispatchUs);
            final dropA2r = matchedActionToRasterUs(dropFirst, dropDispatchUs);
            final dropA2c = matchedActionToCutoffUs(dropFirst, dropDispatchUs);
            if (cloneA2r != null && cloneA2c != null) {
              expect(cloneA2r, greaterThanOrEqualTo(cloneA2c));
              cloneA2rSamples.add(cloneA2r);
              cloneA2cSamples.add(cloneA2c);
              if (cloneFirst?['queue_us'] case final int q when q >= 0) cloneQueueSamples.add(q);
            } else {
              cloneIneligible++;
            }
            if (dropA2r != null && dropA2c != null) {
              expect(dropA2r, greaterThanOrEqualTo(dropA2c));
              dropA2rSamples.add(dropA2r);
              dropA2cSamples.add(dropA2c);
              if (dropFirst?['queue_us'] case final int q when q >= 0) dropQueueSamples.add(q);
            } else {
              dropIneligible++;
            }
            if (dropFirst?['changed_mesh_tiles'] case final int cm) dropChangedMeshTilesTotal += cm;
            if (dropFirst?['changed_mesh_bytes'] case final int cb) dropChangedMeshBytesTotal += cb;

            Map<String, Object?> slim(Map<String, Object?> f) => {
                  'timing_status': f['timing_status'],
                  'e2e_us': f['cutoff_to_handoff_us'],
                  'build_us': f['build_us'],
                  'core_us': f['core_us'],
                  'draw_us': f['draw_us'],
                  'shell_us': f['shell_us'],
                  'queue_us': f['queue_us'],
                  'raster_us': f['raster_us'],
                  'path': f['actual_ink_path'],
                  'direct_exact': f['direct_exact'],
                  'changed_mesh_tiles': f['changed_mesh_tiles'],
                  'changed_mesh_bytes': f['changed_mesh_bytes'],
                };
            cycles.add({
              'cycle': rep,
              'clone_op_us': cloneOpUs,
              'clone_pump_wall_us': clonePumpWallUs,
              'clone_action_to_cutoff_us': cloneA2c,
              'clone_action_to_raster_us': cloneA2r,
              'clone_settle_frames': cloneSettleFrames,
              'clone_trace': [for (final f in cloneTrace) slim(f)],
              'drop_pump_wall_us': dropPumpWallUs,
              'drop_action_to_cutoff_us': dropA2c,
              'drop_action_to_raster_us': dropA2r,
              'drop_lifted_reused': reusedDelta,
              'drop_settle_frames': dropSettleFrames,
              'drop_trace': [for (final f in dropTrace) slim(f)],
            });

            core.undo();
            core.undo();
            expect(core.canUndo(), isFalse);
            await tester.pump(window.cadence);
            core.setTool(tool: core.Tool.select);
            core.setSelectMode(mode: core.SelectMode.rectangle);
            final reSel = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
            await tester.pump(window.cadence);
            await reSel.moveTo(c.translate(120, 120), timeStamp: window.cadence);
            await tester.pump(window.cadence);
            await reSel.up(timeStamp: window.cadence * 2);
            await tester.pump(window.cadence);
            expect(core.selectionCount(), initialSelected);
            final restoredTiles = window.painter.frame.tiles;
            expect(restoredTiles.length, baselineTiles.length);
            for (var i = 0; i < baselineTiles.length; i++) {
              final b = baselineTiles[i];
              final t = restoredTiles[i];
              expect(t.id, b.$1);
              expect((t.transform.scale - b.$2).abs(), lessThan(1e-3));
              expect((t.transform.translateX - b.$3).abs(), lessThan(1e-2));
              expect((t.transform.translateY - b.$4).abs(), lessThan(1e-2));
              expect(t.bounds.length, b.$5.length);
              for (var j = 0; j < b.$5.length; j++) {
                expect((t.bounds[j] - b.$5[j]).abs(), lessThan(1e-1));
              }
            }
            final restoredSelBounds = window.painter.frame.selection?.bounds ?? const <double>[];
            expect(restoredSelBounds.length, baselineSelBounds.length);
            for (var j = 0; j < baselineSelBounds.length; j++) {
              expect((restoredSelBounds[j] - baselineSelBounds[j]).abs(), lessThan(1e-1));
            }
          }

          expect(cloneIneligible, 0);
          expect(dropIneligible, 0);
          result['repeats'] = repeats;
          result['cycles'] = cycles;
          result['clone_ineligible_cycles'] = cloneIneligible;
          result['drop_ineligible_cycles'] = dropIneligible;
          result['drop_changed_mesh_tiles_total'] = dropChangedMeshTilesTotal;
          result['drop_changed_mesh_bytes_total'] = dropChangedMeshBytesTotal;
          result['drop_lifted_reused_total'] = dropLiftedReusedTotal;
          result['clone_action_to_cutoff'] = summarizeMicros(cloneA2cSamples);
          result['clone_action_to_raster'] = summarizeMicros(cloneA2rSamples);
          result['clone_queue'] = summarizeMicros(cloneQueueSamples);
          result['drop_action_to_cutoff'] = summarizeMicros(dropA2cSamples);
          result['drop_action_to_raster'] = summarizeMicros(dropA2rSamples);
          result['drop_queue'] = summarizeMicros(dropQueueSamples);
          result['first_frame_after_clone'] = scoreVelloOperation(
            cloneFramesAll,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: repeats,
            requireDirectDraws: false,
            adapter: adapterName,
          );
          result['selection_drop'] = scoreVelloOperation(
            dropFramesAll,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: repeats,
            requireDirectDraws: false,
            adapter: adapterName,
          );
        } finally {
          await window.direct?.texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
        return result;
      }

      Future<Map<String, Object?>> runMillionStrokeNav() async {
        final records = RunRecords();
        final window = _BenchWindow(tester, records);
        final result = <String, Object?>{};
        try {
          await window.open();
          result['cold_prime'] = await window.prime(1000000);
          final adapterName = window.adapter;
          final center = window.origin + window.clip.center;

          final panFrames = <Map<String, Object?>>[];
          final g = await tester.startGesture(
            center,
            kind: PointerDeviceKind.mouse,
            buttons: kMiddleMouseButton,
          );
          await tester.pump(window.cadence);
          for (var i = 0; i < 40; i++) {
            final dir = i < 20 ? 1.0 : -1.0;
            await window.measureStep(
              () => g.moveBy(Offset(dir * 4.0, dir * 2.0), timeStamp: window.cadence * (i + 1)),
              collected: panFrames,
            );
          }
          await g.up(timeStamp: window.cadence * 42);
          await tester.pump(window.cadence);

          final zoomFrames = <Map<String, Object?>>[];
          for (var i = 0; i < 40; i++) {
            final dy = i < 20 ? -0.5 : 0.5;
            await window.measureStep(
              () async {
                tester.binding.handlePointerEventForSource(
                  PointerScrollEvent(
                    position: center,
                    scrollDelta: Offset(0, dy),
                    timeStamp: window.cadence * (i + 1),
                    viewId: tester.view.viewId,
                    kind: PointerDeviceKind.mouse,
                  ),
                  source: TestBindingEventSource.test,
                );
              },
              collected: zoomFrames,
            );
          }

          await window.drain();
          result['pan'] = scoreVelloOperation(
            panFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 40,
            adapter: adapterName,
          );
          result['zoom'] = scoreVelloOperation(
            zoomFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 40,
            adapter: adapterName,
          );
          result['motion_reject_reasons'] = Map<String, int>.of(
            window.direct?.texture?.motionRejectReasons ?? const {},
          );
          result['memory_end'] = _linuxMemory();
        } finally {
          await window.direct?.texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
        return result;
      }

      Future<Map<String, Object?>> runThreeViewports() async {
        final out = <String, Object?>{};
        for (final width in [375.0, 800.0, 1200.0]) {
          final records = RunRecords();
          final window = _BenchWindow(tester, records, canvasSize: Size(width, 700));
          try {
            await window.open();
            final primeInfo = await window.prime(10000);
            final adapterName = window.adapter;
            final center = window.origin + window.clip.center;
            final panFrames = <Map<String, Object?>>[];
            final g = await tester.startGesture(
              center,
              kind: PointerDeviceKind.mouse,
              buttons: kMiddleMouseButton,
            );
            await tester.pump(window.cadence);
            for (var i = 0; i < 24; i++) {
              final dir = i < 12 ? 1.0 : -1.0;
              await window.measureStep(
                () => g.moveBy(Offset(dir * 2.0, dir * 1.0), timeStamp: window.cadence * (i + 1)),
                collected: panFrames,
              );
            }
            await g.up(timeStamp: window.cadence * 26);
            await window.drain();
            out['${width.toInt()}px'] = {
              'cold_prime': primeInfo,
              'pan': scoreVelloOperation(
                panFrames,
                rendererMode: mode,
                timingSource: 'FrameTiming',
                expectedActionFrames: 24,
                adapter: adapterName,
              ),
            };
          } finally {
            await window.direct?.texture?.dispose();
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
          }
        }
        return out;
      }

      Future<Map<String, Object?>> runDeviceLoss() async {
        if (mode != 'vello_direct') {
          return {'skipped': 'only applicable to vello_direct'};
        }
        final reported = <String>[];
        final previous = FlutterError.onError;
        FlutterError.onError = (details) {
          if (details.exception is DirectUnavailable) {
            reported.add(details.exceptionAsString());
          } else {
            previous?.call(details);
          }
        };
        final records = RunRecords();
        final window = _BenchWindow(tester, records, canvasSize: const Size(800, 700));
        try {
          await window.open();
          await window.prime(1000);
          final direct = window.direct!;
          final texture = direct.texture!;
          final beforeId = texture.targetId;
          final beforePath = window.actualInkPath;
          final beforeStrokes = core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length;

          final lossWatch = Stopwatch()..start();
          if (beforeId != null) await core.velloDirectClose(target: beforeId);
          core.setTool(tool: core.Tool.draw);
          for (var n = 0; n < 16; n++) {
            final id = BigInt.from(50000 + n);
            final t = (50000 + n) * 10000;
            core.pointerDown(id: id, x: 100, y: 200 + n * 3.0, tUs: BigInt.from(t));
            core.pointerMove(id: id, x: 260, y: 200 + n * 3.0, tUs: BigInt.from(t + 4000));
            core.pointerUp(id: id, tUs: BigInt.from(t + 8000));
          }
          window._rebuild();
          await tester.pump(const Duration(milliseconds: 20));
          final duringLossPath = window.actualInkPath;

          var recovered = false;
          for (var i = 0; i < 300; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 20));
            if (texture.opened && texture.targetId != beforeId && direct.usedInLastPaint) {
              recovered = true;
              break;
            }
          }
          final recoveryMs = lossWatch.elapsedMilliseconds;
          final afterStrokes = core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length;
          return {
            'before_target_id': beforeId,
            'after_target_id': texture.targetId,
            'before_path': beforePath,
            'during_loss_path': duringLossPath,
            'after_path': window.actualInkPath,
            'recovered': recovered,
            'recoveries': texture.recoveries,
            'recovery_ms': recoveryMs,
            'reported_errors': reported.length,
            'strokes_before': beforeStrokes,
            'strokes_after': afterStrokes,
            'edits_preserved': afterStrokes >= beforeStrokes + 16,
          };
        } finally {
          FlutterError.onError = previous;
          await window.direct?.texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      }

      Future<Map<String, Object?>> runExports() async {
        core.loadScene(seed: BigInt.from(fixtureSeed), strokes: 200);
        core.frame(width: 1200, height: 800, frameIntervalUs: BigInt.from(8333));
        final canvasId = Uint8List.fromList(List.filled(16, 7));
        final cnvl = await core.saveDocument(canvasId: canvasId);
        final snapshot = core.exportSnapshot(viewportW: 1200, viewportH: 800);
        final exporter = CanvasExport(
          snapshot: snapshot,
          pages: false,
          overlap: HighlighterOverlap.blend,
          screenPng: null,
        );
        try {
          final pdfWatch = Stopwatch()..start();
          final pdfBytes = await exporter.bytes(
            const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas),
          );
          final pdfUs = pdfWatch.elapsedMicroseconds;
          final svgWatch = Stopwatch()..start();
          final svgBytes = await exporter.bytes(
            const ExportChoice(ExportFormat.svg, ExportRange.wholeCanvas),
          );
          final svgUs = svgWatch.elapsedMicroseconds;
          final pngWatch = Stopwatch()..start();
          final pngBytes = await exporter.bytes(
            const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas),
          );
          final pngUs = pngWatch.elapsedMicroseconds;
          final codec = await ui.instantiateImageCodec(pngBytes);
          final frameInfo = await codec.getNextFrame();
          final decodedRgba = (await frameInfo.image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
          final pngWidth = frameInfo.image.width;
          final pngHeight = frameInfo.image.height;
          frameInfo.image.dispose();
          codec.dispose();
          final pdfHeader = pdfBytes.length >= 8
              ? String.fromCharCodes(pdfBytes.sublist(0, 8))
              : '';
          final svgText = utf8.decode(svgBytes);
          return {
            'cnvl_bytes': cnvl.length,
            'cnvl_fnv1a64': fnv1a64Hex(cnvl),
            'pdf_bytes': pdfBytes.length,
            'pdf_fnv1a64': fnv1a64Hex(pdfBytes),
            'pdf_us': pdfUs,
            'pdf_valid_header': pdfHeader.startsWith('%PDF-'),
            'svg_bytes': svgBytes.length,
            'svg_fnv1a64': fnv1a64Hex(svgBytes),
            'svg_us': svgUs,
            'svg_valid': svgText.contains('<svg') && svgText.contains('</svg>'),
            'png_bytes': pngBytes.length,
            'png_width': pngWidth,
            'png_height': pngHeight,
            'png_rgba_fnv1a64': fnv1a64Hex(decodedRgba.buffer.asUint8List()),
            'png_us': pngUs,
            'png_valid_header': pngBytes.length >= 4 &&
                pngBytes[0] == 0x89 &&
                pngBytes[1] == 0x50 &&
                pngBytes[2] == 0x4E &&
                pngBytes[3] == 0x47,
          };
        } finally {
          snapshot.dispose();
        }
      }

      workloads['pen_10k'] = await runPenWorkload(handwritingCount);
      writeReport();
      workloads['pen_100k'] = await runPenWorkload(100000);
      writeReport();
      workloads['selection_duplicate_drop_10k'] = await runSelectionDuplicateDrop(10000);
      writeReport();
      workloads['selection_duplicate_drop_100k'] = await runSelectionDuplicateDrop(100000);
      writeReport();
      workloads['selection_duplicate_drop_repeats_100k'] =
          await runSelectionDuplicateDropRepeats(100000, repeats: 5);
      writeReport();
      workloads['million_stroke_nav'] = await runMillionStrokeNav();
      writeReport();
      workloads['viewports'] = await runThreeViewports();
      writeReport();
      workloads['device_loss'] = await runDeviceLoss();
      writeReport();
      workloads['exports'] = await runExports();
      writeReport();
      debugPrint('VELLO_PROFILE_FULL_DONE mode=$mode out=$outPath');
    }, timeout: const Timeout(Duration(minutes: 25)));
  }

  if (suite == 'soak') {
    final workload = Platform.environment['CANVELIS_SOAK_WORKLOAD'] ??
        const String.fromEnvironment('CANVELIS_SOAK_WORKLOAD', defaultValue: 'growing');
    testWidgets('vello memory and stability soak', (tester) async {
      if (workload != 'growing' && workload != 'balanced') {
        throw ArgumentError.value(workload, 'CANVELIS_SOAK_WORKLOAD');
      }
      final balanced = workload == 'balanced';
      final mode = _rendererMode();
      const captureCapacity = 4096;
      final intervalLatencies = <int>[];
      final intervalPaths = <String, int>{};
      final totalPaths = <String, int>{};
      var droppedLatencies = 0;
      var totalDroppedLatencies = 0;
      var windowMatchedFrames = 0;
      var windowAmbiguousFrames = 0;
      var intervalMatchedFrames = 0;
      var intervalAmbiguousFrames = 0;
      int? windowStartFrameId;
      int? windowEndFrameId;
      bool inWindow(int fid) {
        final start = windowStartFrameId;
        if (start == null || fid < start) return false;
        final end = windowEndFrameId;
        return end == null || fid < end;
      }
      final records = RunRecords(
        maxLines: captureCapacity,
        recordFrameMemory: false,
        onMatchedFrame: (frame) {
          final fid = frame['frame_id'] as int;
          if (!inWindow(fid)) return;
          windowMatchedFrames++;
          intervalMatchedFrames++;
          if (intervalLatencies.length == captureCapacity) {
            droppedLatencies++;
            totalDroppedLatencies++;
          } else {
            intervalLatencies.add(frame['cutoff_to_handoff_us'] as int);
          }
          if (inkPathOf(frame) case final path?) {
            intervalPaths[path] = (intervalPaths[path] ?? 0) + 1;
            totalPaths[path] = (totalPaths[path] ?? 0) + 1;
          }
        },
        onAmbiguousFrame: (frame) {
          final fid = frame['frame_id'] as int;
          if (!inWindow(fid)) return;
          windowAmbiguousFrames++;
          intervalAmbiguousFrames++;
        },
      );
      final window = _BenchWindow(tester, records);
      final rssSamples = <(double, int)>[];
      var samplesCount = 0;
      Map<String, Object?>? lastSample;
      IOSink? logSink;
      if (rawLogPath != null && rawLogPath.isNotEmpty) {
        final f = File(rawLogPath)..parent.createSync(recursive: true);
        logSink = f.openWrite(mode: FileMode.write);
      }

      var stoppedForSafety = false;
      String? safetyReason;
      var cycles = 0;
      var activeUs = 0;
      var idleUs = 0;
      const primeStrokes = 20000;
      const sampleInterval = Duration(seconds: 15);
      final warmupDuration = balanced ? const Duration(seconds: 30) : Duration.zero;
      const minAvailableBytes = 1024 * 1024 * 1024;
      const maxProcessRssBytes = 4 * 1024 * 1024 * 1024;

      try {
        await window.open();
        final primeInfo = await window.prime(primeStrokes);
        report['hardware'] = {
          'refresh_hz': window.refreshHz,
          'device_pixel_ratio': tester.view.devicePixelRatio,
          'logical_size': [window.size.width, window.size.height],
          'adapter': window.adapter,
          'software_adapter': isSoftwareAdapter(window.adapter),
        };

        final watch = Stopwatch();
        final targetDuration = Duration(minutes: soakMinutes);
        var nextSampleAt = sampleInterval;
        final center = balanced ? window.clip.center : window.origin + window.clip.center;
        var strokeId = 100000;

        int? checkMemory(Map<String, int?> mem) {
          final rss = mem['vm_rss_bytes'] ?? residentBytes();
          final avail = mem['mem_available_bytes'];
          if (avail != null && avail < minAvailableBytes) {
            stoppedForSafety = true;
            safetyReason = 'system MemAvailable dropped to ${avail ~/ (1024 * 1024)} MiB';
          } else if (rss != null && rss > maxProcessRssBytes) {
            stoppedForSafety = true;
            safetyReason = 'process VmRSS reached ${rss ~/ (1024 * 1024)} MiB';
          }
          return rss;
        }

        var prevTotalFrames = 0;

        Future<void> recordSample() async {
          final elapsedSec = watch.elapsedMilliseconds / 1000.0;
          final mem = _linuxMemory();
          final rss = checkMemory(mem);
          if (rss != null) rssSamples.add((elapsedSec, rss));
          final latency = summarizeMicros(intervalLatencies);
          final rustStats = core.debugSessionStats();
          final pics = window.pictures;
          final curTotal = windowEndFrameId ?? records.totalFrames;
          final intExpected = curTotal - prevTotalFrames;
          final intMatched = intervalMatchedFrames;
          final intAmbiguous = intervalAmbiguousFrames;
          final intUnmatched = intExpected - intMatched - intAmbiguous;
          prevTotalFrames = curTotal;
          final row = <String, Object?>{
            'elapsed_s': double.parse(elapsedSec.toStringAsFixed(1)),
            'cycles': cycles,
            'workload': workload,
            'rss_bytes': rss,
            'interval_active_us': activeUs,
            'interval_idle_us': idleUs,
            'interval_expected_frames': intExpected,
            'interval_matched_frames': intMatched,
            'interval_ambiguous_frames': intAmbiguous,
            'interval_unmatched_frames': intUnmatched,
            'interval_cutoff_to_handoff_us': {
              ...latency,
              'dropped': droppedLatencies,
            },
            'interval_ink_paths': Map<String, int>.from(intervalPaths),
            'retained_records': records.retainedCounts,
            'rust_stats': {
              'tile_count': rustStats.tileCount.toInt(),
              'empty_tile_count': rustStats.emptyTileCount.toInt(),
              'stroke_count': rustStats.strokeCount.toInt(),
              'undo_len': rustStats.undoLen.toInt(),
              'redo_len': rustStats.redoLen.toInt(),
              'mesh_shared_bytes': rustStats.meshSharedBytes.toInt(),
              'mesh_tile_bytes': rustStats.meshTileBytes.toInt(),
              'direct_reserved_bytes': rustStats.directReservedBytes.toInt(),
            },
            'dart_stats': {
              'ink_tile_count': pics.debugInkTileCount,
              'generation_count': pics.debugGenerationCount,
              'image_bytes': pics.debugImageBytes,
              'direct_ink_count': window.direct?.texture?.debugInkCount ?? 0,
              'direct_sent_count': window.direct?.texture?.debugSentCount ?? 0,
            },
            if (balanced) ...{
              'expected_document_strokes': primeStrokes,
              'can_undo': core.canUndo(),
              'can_redo': core.canRedo(),
            },
            'actual_ink_path': window.actualInkPath,
            'composition_path': window.actualCompositionPath,
            'adapter': window.adapter,
            'vello_ready': window.vello?.ready,
            'vello_bytes': window.vello?.bytes,
            'direct_opened': window.direct?.texture?.opened,
            'direct_rendered': window.direct?.texture?.rendered,
            'direct_recoveries': window.direct?.texture?.recoveries,
            'direct_failure': window.direct?.texture?.failure,
            ...mem,
          };
          samplesCount++;
          lastSample = row;
          intervalLatencies.clear();
          intervalPaths.clear();
          intervalMatchedFrames = 0;
          intervalAmbiguousFrames = 0;
          droppedLatencies = 0;
          activeUs = 0;
          idleUs = 0;
          logSink?.writeln(jsonEncode(row));
          await logSink?.flush();
        }

        Future<void> runCycle(int cycle) async {
          core.setTool(tool: core.Tool.draw);
          final id = BigInt.from(++strokeId);
          final tBase = strokeId * (balanced ? 32000 : 10000);
          final x0 = balanced ? center.dx - 47 : 120.0 + (cycle % 15) * 40.0;
          final y0 = balanced ? center.dy + 11 : 180.0 + ((cycle ~/ 15) % 10) * 40.0;
          core.pointerDown(id: id, x: x0, y: y0, tUs: BigInt.from(tBase));
          for (var s = 1; s <= 6; s++) {
            core.pointerMove(
              id: id,
              x: x0 + s * 12.0,
              y: y0 + (s.isEven ? 6.0 : -6.0),
              tUs: BigInt.from(tBase + s * 4000),
            );
            window._rebuild();
            await tester.pump(window.cadence);
          }
          core.pointerUp(id: id, tUs: BigInt.from(tBase + 28000));
          window._rebuild();
          await tester.pump(window.cadence);
          if (balanced && (!core.canUndo() || core.canRedo())) {
            throw StateError('Balanced soak must commit a fresh stroke each cycle');
          }

          for (var i = 0; i < 6; i++) {
            core.pan(dx: i < 3 ? 18.0 : -18.0, dy: i < 3 ? 9.0 : -9.0);
            window._rebuild();
            await tester.pump(window.cadence);
          }

          core.zoomAt(x: center.dx, y: center.dy, factor: 1.25);
          window._rebuild();
          await tester.pump(window.cadence);
          core.zoomAt(x: center.dx, y: center.dy, factor: 0.8);
          window._rebuild();
          await tester.pump(window.cadence);

          if (balanced || cycle % 10 == 0) {
            core.undo();
            window._rebuild();
            await tester.pump(window.cadence);
          }
          if (balanced || cycle % 40 == 0) {
            core.redo();
            window._rebuild();
            await tester.pump(window.cadence);
          }

          if (balanced) {
            core.undo();
            window._rebuild();
            await tester.pump(window.cadence);
            if (core.canUndo() || !core.canRedo()) {
              throw StateError('Balanced soak must end each cycle with one redoable edit');
            }
          }
        }

        Map<String, Object?> summarizeSoak({bool completed = false}) {
          final startId = windowStartFrameId ?? records.totalFrames;
          final endId = windowEndFrameId ?? records.totalFrames;
          final expected = endId - startId;
          final matched = windowMatchedFrames;
          final ambiguous = windowAmbiguousFrames;
          final unmatched = expected - matched - ambiguous;
          return {
            'completed': completed,
            'target_minutes': soakMinutes,
            'elapsed_seconds': double.parse((watch.elapsedMilliseconds / 1000.0).toStringAsFixed(1)),
            'cycles': cycles,
            'workload': workload,
            'warmup_seconds': warmupDuration.inSeconds,
            'stopped_for_safety': stoppedForSafety,
            'safety_reason': safetyReason,
            'window_start_frame_id': startId,
            'window_end_frame_id': endId,
            'expected_frames': expected,
            'matched_frames': matched,
            'callback_matched_frames': matched,
            'ambiguous_frames': ambiguous,
            'unmatched_frames': unmatched,
            'dropped_latencies': totalDroppedLatencies,
            'total_ink_paths': Map<String, int>.from(totalPaths),
            'cold_prime': primeInfo,
            'memory_summary': summarizeMemorySoak(rssSamples),
            'samples_count': samplesCount,
            'last_sample': lastSample,
          };
        }

        checkMemory(_linuxMemory());
        if (balanced) {
          final warmup = Stopwatch()..start();
          var nextSafetyCheck = sampleInterval;
          var warmupCycles = 0;
          while (warmup.elapsed < warmupDuration && !stoppedForSafety) {
            await runCycle(++warmupCycles);
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
            if (warmup.elapsed >= nextSafetyCheck) {
              checkMemory(_linuxMemory());
              nextSafetyCheck += sampleInterval;
            }
          }
        }

        windowStartFrameId = records.totalFrames;
        prevTotalFrames = windowStartFrameId;
        watch.start();
        await recordSample();
        while (watch.elapsed < targetDuration && !stoppedForSafety) {
          final cycleStartUs = watch.elapsedMicroseconds;
          await runCycle(++cycles);
          final idleStartUs = watch.elapsedMicroseconds;
          activeUs += idleStartUs - cycleStartUs;
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          idleUs += watch.elapsedMicroseconds - idleStartUs;
          if (watch.elapsed >= nextSampleAt) {
            await recordSample();
            nextSampleAt = watch.elapsed + sampleInterval;
            report['workloads'] = {'soak': summarizeSoak()};
            writeReport();
          }
        }

        watch.stop();
        windowEndFrameId = records.totalFrames;
        final expectedInWindow = windowEndFrameId - windowStartFrameId;
        final drainWatch = Stopwatch()..start();
        while (windowMatchedFrames + windowAmbiguousFrames < expectedInWindow &&
            drainWatch.elapsedMilliseconds < 600) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        }
        await recordSample();
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 5)));
        await tester.pump(window.cadence);
        final afterIdleMem = _linuxMemory();
        final platformStatsBeforeRelieve = await window.direct?.texture?.platformStats();
        window.vello?.relieve();
        window.pictures.composer?.relieve();
        await tester.runAsync(() async {
          await window.direct?.texture?.flushCloses();
        });
        for (var p = 0; p < 4; p++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
          await tester.pump(window.cadence);
        }
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
        final afterPressureMem = _linuxMemory();
        final platformStats = platformStatsBeforeRelieve;
        core.newCanvas();
        window._rebuild();
        await tester.pump(window.cadence);
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
        final afterCloseMem = _linuxMemory();
        final afterCloseRust = core.debugSessionStats();
        report['workloads'] = {
          'soak': {
            ...summarizeSoak(completed: !stoppedForSafety),
            'post_idle_rss_bytes': afterIdleMem['vm_rss_bytes'],
            'post_pressure_rss_bytes': afterPressureMem['vm_rss_bytes'],
            'post_close_rss_bytes': afterCloseMem['vm_rss_bytes'],
            'post_close_rust_stats': {
              'tile_count': afterCloseRust.tileCount.toInt(),
              'empty_tile_count': afterCloseRust.emptyTileCount.toInt(),
              'stroke_count': afterCloseRust.strokeCount.toInt(),
              'undo_len': afterCloseRust.undoLen.toInt(),
              'redo_len': afterCloseRust.redoLen.toInt(),
              'mesh_shared_bytes': afterCloseRust.meshSharedBytes.toInt(),
              'mesh_tile_bytes': afterCloseRust.meshTileBytes.toInt(),
              'direct_reserved_bytes': afterCloseRust.directReservedBytes.toInt(),
            },
            'final_platform_stats': platformStats,
          },
        };
        writeReport();
        debugPrint('VELLO_PROFILE_SOAK_DONE mode=$mode cycles=$cycles elapsed_s=${watch.elapsed.inSeconds} '
            'stopped_for_safety=$stoppedForSafety');
      } finally {
        await logSink?.flush();
        await logSink?.close();
        await window.direct?.texture?.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    }, timeout: Timeout(Duration(minutes: soakMinutes + 10)));
  }

  if (suite == 'mixed') {
    testWidgets('mixed synthetic workloads and release latency controls', (tester) async {
      await runMixedBenchmarkSuite(
        tester: tester,
        binding: binding,
        mode: _rendererMode(),
        report: report,
        workloads: report['workloads']! as Map<String, Object?>,
        createHost: (records) => _BenchWindow(tester, records),
        readMemory: _linuxMemory,
        writeReport: writeReport,
      );
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  if (suite == 'perf_focus') {
    testWidgets('focused cpu zoom and mixed revisit attribution', (tester) async {
      await runPerfFocusSuite(
        tester: tester,
        binding: binding,
        mode: _rendererMode(),
        report: report,
        workloads: report['workloads']! as Map<String, Object?>,
        createHost: (records) => _BenchWindow(tester, records),
        readMemory: _linuxMemory,
        writeReport: writeReport,
      );
    }, timeout: const Timeout(Duration(minutes: 15)));
  }
}
