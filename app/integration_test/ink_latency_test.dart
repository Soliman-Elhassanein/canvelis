import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart'
    show CanvasPainter, FlutterPresenter, RecordingPainter, ScreenExport;
import 'package:canvelis/canvas/render/picture_memory.dart' show Kept;
import 'package:canvelis/canvas/render/vello_texture.dart' show DirectVelloTiles, VelloGlCollector;
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/screens/ink_benchmark.dart' show dragStep;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart' show coreChanged;
import 'canvas_core_benchmark.dart' show handwritingCount, inkLatencyPhases;

const realCanvas = String.fromEnvironment('PERF_CANVAS');
const resultsPath = String.fromEnvironment('PERF_OUT');
const stress = bool.fromEnvironment('PERF_STRESS');
const _mode = String.fromEnvironment('CANVELIS_VELLO_DIRECT', defaultValue: 'auto');
const _requireDirect = _mode == 'force' || _mode == 'on';

const viewport = Size(1920, 1080);
const inkArea = Rect.fromLTRB(320, 200, 1640, 940);
const lassoArea = Rect.fromLTRB(240, 140, 1720, 1010);

int percentile(List<int> values, double p) {
  if (values.isEmpty) return 0;
  final sorted = values.toList()..sort();
  return sorted[math.min(sorted.length - 1, (p * sorted.length).ceil() - 1)];
}

const coldFrames = 3;
const steadyFrameUsP95 = 8333;

Offset dragEnd(Offset by) => dragStep(by, 1);

String coordinates(Offset value) => '(${value.dx},${value.dy})';

class _DragEvents with WidgetsBindingObserver {
  int step = 0;
  final changes = <String>[];

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => changes.add('$step:${state.name}');

  @override
  void didChangeMetrics() => changes.add('$step:metrics');
}

class Phase {
  Phase(this.name, this.rows);

  final String name;
  final List<Map<String, Object?>> rows;
  var recorded = 0;

  List<int> field(String key, {bool cold = false}) {
    final picked = cold ? rows.take(coldFrames) : rows.skip(coldFrames);
    return [for (final row in picked) if (row[key] case final int v) v];
  }

  Map<String, Object?> summary() => {
    'phase': name,
    'frames': rows.length,
    'recorded': recorded,
    'timed': field('raster_us').length + field('raster_us', cold: true).length,
    'cold': [
      for (final row in rows.take(coldFrames))
        {for (final key in ['core_us', 'draw_us', 'build_us', 'queue_us', 'raster_us', 'frame_us']) key: row[key]},
    ],
    for (final key in ['core_us', 'draw_us', 'build_us', 'raster_us', 'queue_us', 'frame_us']) ...{
      '${key}_cold_max': field(key, cold: true).fold<int>(0, math.max),
      '${key}_p50': percentile(field(key), 0.5),
      '${key}_p95': percentile(field(key), 0.95),
      '${key}_max': field(key).fold<int>(0, math.max),
    },
  };
}

Rect _root(WidgetTester tester) => Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);

double _inputScale(Size root) => math.min(1.0, math.min(root.width / 1200, root.height / 800));

double _canvasScale(WidgetTester tester, GlobalKey boundary) {
  final root = _root(tester);
  final finder = find.byKey(boundary);
  final canvas = tester.getRect(finder);
  final scale = _inputScale(root.size);
  final physical = tester.view.physicalSize;
  final bounds = 'root=${root.width}x${root.height} canvas=${coordinates(canvas.topLeft)}..'
      '${coordinates(canvas.bottomRight)} scale=$scale physical=${physical.width}x${physical.height} '
      'dpr=${tester.view.devicePixelRatio}';
  debugPrint(bounds);
  expect(tester.getSize(finder), viewport, reason: bounds);
  expect(canvas.topLeft, Offset.zero, reason: bounds);
  expect(canvas.width / viewport.width, closeTo(scale, 1e-9), reason: bounds);
  expect(canvas.height / viewport.height, closeTo(scale, 1e-9), reason: bounds);
  return scale;
}

Offset _start(WidgetTester tester, Offset point) {
  final root = _root(tester);
  final bounds = 'gesture start=${coordinates(point)} root=${root.width}x${root.height}';
  debugPrint(bounds);
  expect(root.contains(point), isTrue, reason: bounds);
  return point;
}

Future<void> _gesture(WidgetTester tester, Offset from, Iterable<Offset> moves, {
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  int buttons = kPrimaryButton,
  _DragEvents? events,
  void Function()? onFrame,
  void Function()? beforeUp,
}) async {
  final gesture = await tester.startGesture(_start(tester, from), kind: kind, buttons: buttons);
  try {
    await tester.pump();
    onFrame?.call();
    for (final (i, point) in moves.indexed) {
      events?.step = i + 1;
      await gesture.moveTo(point);
      await tester.pump();
      onFrame?.call();
    }
    beforeUp?.call();
  } catch (_) {
    await gesture.cancel();
    rethrow;
  }
  await gesture.up();
}

Future<void> _lasso(WidgetTester tester, double scale) async {
  final ring = [lassoArea.topLeft, lassoArea.topRight, lassoArea.bottomRight, lassoArea.bottomLeft,
    lassoArea.topLeft.translate(0, 1)];
  await _gesture(tester, ring.first * scale, [
    for (var i = 1; i < ring.length; i++)
      for (var step = 1; step <= 8; step++)
        Offset.lerp(ring[i - 1], ring[i], step / 8)! * scale,
  ]);
  await tester.pump();
}

String _renderer(String label, DirectVelloTiles? direct, bool participated, Map<String, Object?> stats) {
  final texture = direct?.texture;
  final acquired = stats['acquired'];
  final verified = texture != null && texture.opened && texture.rendered > 0 &&
      participated && acquired is int && acquired > 0;
  final renderer = verified
      ? (_requireDirect ? 'direct' : 'auto (no GPU credit)')
      : '$_mode fallback (no GPU credit)';
  final evidence = '$label mode=$_mode renderer=$renderer opened=${texture?.opened} failure=${texture?.failure} '
      'rendered=${texture?.rendered} participated=$participated acquired=$acquired';
  debugPrint(evidence);
  if (_requireDirect) expect(verified, isTrue, reason: evidence);
  return renderer;
}

Future<void> _unmount(WidgetTester tester, DirectVelloTiles? direct) async {
  try {
    await direct?.texture?.dispose();
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }
}

Widget _canvasAt(Widget child, {required Key boundaryKey}) => OverflowBox(
  alignment: Alignment.topLeft,
  minWidth: 0,
  maxWidth: viewport.width,
  minHeight: 0,
  maxHeight: viewport.height,
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(size: viewport),
      child: Transform.scale(
        scale: _inputScale(MediaQuery.sizeOf(context)),
        alignment: Alignment.topLeft,
        child: RepaintBoundary(
          key: boundaryKey,
          child: SizedBox.fromSize(
            size: viewport,
            child: VelloGlCollector(child: MaterialApp(home: child)),
          ),
        ),
      ),
    ),
  ),
);

int _channelGap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    most = math.max(most, (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs());
  }
  return most;
}

bool _green(int rgba) {
  final g = (rgba >> 16) & 0xff;
  return g > (rgba >> 24) + 40 && g > ((rgba >> 8) & 0xff) + 40;
}

({int ink, int far, int farInterior, int stray, int greenInk, int greenInterior, int missingGreen}) _compareSample(
  ByteData shown,
  ByteData reference,
  double ratio, {
  Rect area = const Rect.fromLTRB(320, 200, 1280, 880),
}) {
  final width = (viewport.width * ratio).ceil();
  final paper = reference.getUint32(0);
  var ink = 0;
  var far = 0;
  var farInterior = 0;
  var stray = 0;
  var greenInk = 0;
  var greenInterior = 0;
  var missingGreen = 0;
  for (var y = (area.top * ratio).round(); y < (area.bottom * ratio).round(); y++) {
    for (var x = (area.left * ratio).round(); x < (area.right * ratio).round(); x++) {
      final i = (y * width + x) * 4;
      final ref = reference.getUint32(i);
      final actual = shown.getUint32(i);
      final gap = _channelGap(actual, ref);
      if (_channelGap(ref, paper) > 64) {
        ink++;
        if (gap > 64) {
          far++;
          if (_channelGap(reference.getUint32(i - 4), paper) > 64 &&
              _channelGap(reference.getUint32(i + 4), paper) > 64 &&
              _channelGap(reference.getUint32(i - width * 4), paper) > 64 &&
              _channelGap(reference.getUint32(i + width * 4), paper) > 64) {
            farInterior++;
          }
        }
        if (_green(ref)) {
          greenInk++;
          if (ref == 0x2e7d32ff &&
              _green(reference.getUint32(i - 4)) && _green(reference.getUint32(i + 4)) &&
              _green(reference.getUint32(i - width * 4)) && _green(reference.getUint32(i + width * 4))) {
            greenInterior++;
            if (!_green(actual) || gap > 64) missingGreen++;
          }
        }
      } else if (gap > 64) {
        stray++;
      }
    }
  }
  return (ink: ink, far: far, farInterior: farInterior, stray: stray, greenInk: greenInk,
      greenInterior: greenInterior, missingGreen: missingGreen);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  Future<void> seedStrokes(int count, double zoom) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: viewport.width, height: viewport.height, frameIntervalUs: BigInt.from(8333));
    if (zoom != 1) core.zoomAt(x: viewport.width / 2, y: viewport.height / 2, factor: zoom);
    core.setTool(tool: core.Tool.draw);
    final random = math.Random(42);
    final rows = math.sqrt(count * inkArea.height / inkArea.width).ceil();
    final perRow = (count / rows).ceil();
    for (var i = 0; i < count; i++) {
      final x = inkArea.left + (i % perRow + random.nextDouble()) * inkArea.width / perRow;
      final y = inkArea.top + (i ~/ perRow + random.nextDouble()) * inkArea.height / rows;
      final id = BigInt.from(i + 1);
      core.pointerDown(id: id, x: x, y: y, tUs: BigInt.zero);
      core.pointerMove(id: id, x: x + 4 + random.nextDouble() * 6, y: y + random.nextDouble() * 6 - 3,
        tUs: BigInt.from(8000));
      core.pointerMove(id: id, x: x + 8 + random.nextDouble() * 8, y: y + random.nextDouble() * 8 - 4,
        tUs: BigInt.from(16000));
      core.pointerUp(id: id, tUs: BigInt.from(24000));
    }
  }

  Future<int> savedBytes() async => (await core.saveDocument(canvasId: Uint8List(16))).length;

  Offset? shared(List<VisibleTile> before, List<VisibleTile> after) {
    final was = {for (final tile in before) tile.id: tile.bounds};
    Offset? shift;
    for (final tile in after) {
      final old = was[tile.id];
      if (old == null) continue;
      final moved = Offset(tile.bounds[0] - old[0], tile.bounds[1] - old[1]);
      if (shift != null && (moved - shift).distance > 0.01) return null;
      shift = moved;
    }
    return shift;
  }

  void steady(List<Phase> phases, String name, List<String> requiredPhases) {
    for (final label in requiredPhases) {
      final p = phases.firstWhere((p) => p.name == label);
      final timed = p.field('frame_us');
      expect(timed.length, greaterThanOrEqualTo(20), reason: '$name $label: only ${timed.length} steady frames timed');
      expect(timed.length, greaterThanOrEqualTo((0.9 * (p.recorded - coldFrames)).ceil()),
        reason: '$name $label: ${timed.length} of ${p.recorded - coldFrames} steady frames matched their timings');
      expect(percentile(timed, 0.95), lessThanOrEqualTo(steadyFrameUsP95),
        reason: '$name $label build+queue+raster p95');
    }
  }

  Future<void> run(
    WidgetTester tester,
    String name, {
    int? seeded,
    int pumpsAfterClone = 20,
    bool dragSelection = true,
    bool overlay = false,
  }) async {
    final records = RunRecords();
    final boundary = GlobalKey();
    late final double scale;
    final phases = <Phase>[];
    final requiredPhases = inkLatencyPhases(seeded, dragSelection: dragSelection);
    final write = requiredPhases.contains('pen');
    var mark = 0;
    void phase(String label) {
      final rows = records.lines.skip(mark).where((line) => line['kind'] == 'frame').toList();
      mark = records.lines.length;
      phases.add(Phase(label, rows));
    }

    Future<void> drag(Offset from, Offset by, int steps,
        {PointerDeviceKind kind = PointerDeviceKind.mouse,
        int buttons = kPrimaryButton,
        void Function()? onFrame}) async {
      await _gesture(tester, from, [
        for (var i = 1; i <= steps; i++) from + dragStep(by, i / steps) * scale,
      ], kind: kind, buttons: buttons, onFrame: onFrame);
      await tester.pump();
      onFrame?.call();
    }

    DirectVelloTiles? direct;
    try {
      var settings = DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left,
        performance: PerformanceOptions(overlay: overlay));
      await tester.pumpWidget(_canvasAt(CanvasScreen(
        inkLayer: false,
        records: records,
        settings: settings,
        onUpdateSettings: (next) async => settings = next,
      ), boundaryKey: boundary));
      await tester.pump();
      final surface = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
      final painter = tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
      final rendererOwner = painter.presenter as FlutterPresenter;
      final vello = rendererOwner.vello;
      direct = vello is DirectVelloTiles ? vello : null;
      final before = await savedBytes();
      phase('open');

      const measureCpu = _mode == 'off' && !bool.fromEnvironment('CANVELIS_VELLO_GPU', defaultValue: true);
      String Function() measureCpuInk() {
        final start = rendererOwner.cpuInkStats;
        return () {
          final end = rendererOwner.cpuInkStats;
          return 'recordings=${end.recordings - start.recordings} record_us=${end.recordUs - start.recordUs} '
              'replays=${end.replays - start.replays} submit_us=${end.submitUs - start.submitUs} '
              'record_attempts=${end.recordAttempts - start.recordAttempts} '
              'record_attempt_us=${end.recordAttemptUs - start.recordAttemptUs} '
              'replay_attempts=${end.replayAttempts - start.replayAttempts} '
              'submit_attempt_us=${end.submitAttemptUs - start.submitAttemptUs}';
        };
      }

      final redrawStats = measureCpu ? measureCpuInk() : null;
      for (var i = 0; i < 30; i++) {
        coreChanged(tester);
        await tester.pump();
      }
      phase('no-input redraw');
      final redrawInk = redrawStats?.call();

      scale = _canvasScale(tester, boundary);
      var drawn = before;
      if (write) {
        await drag(const Offset(900, 520) * scale, const Offset(260, 90), 90, kind: PointerDeviceKind.stylus);
        phase('pen');
        drawn = await savedBytes();
        expect(drawn, greaterThan(before));
      }

      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      await _lasso(tester, scale);
      phase('lasso');
      final selected = core.selectionCount();
      final strokesBeforeClone = core.debugSessionStats().strokeCount;
      if (seeded != null) {
        expect(selected, inInclusiveRange(seeded, write ? seeded + 1 : seeded), reason: 'the lasso takes every seeded stroke');
      } else {
        expect(selected, greaterThan(1000), reason: 'the lasso takes the canvas in bulk');
      }

      final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
      String snapshot() {
        final painter = tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
        final view = tester.view;
        final size = tester.getSize(surface);
        return 'canvas=${size.width}x${size.height} origin=${coordinates(tester.getTopLeft(surface))} '
            'physical=${view.physicalSize.width}x${view.physicalSize.height} dpr=${view.devicePixelRatio} '
            'selection=${painter.frame.selection?.bounds.toList()} moved=${painter.frame.selection?.moved.toList()}';
      }
      final original = tester.getCenter(moveHandle);
      await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
      for (var i = 0; i < pumpsAfterClone; i++) {
        await tester.pump();
      }
      phase('clone');
      expect(core.selectionCount(), selected);
      final cloned = core.debugSessionStats().strokeCount - strokesBeforeClone;
      expect(cloned, seeded == null ? greaterThan(BigInt.zero) : equals(BigInt.from(selected)), reason: '$name clone');
      expect(await savedBytes(), greaterThan(drawn + selected * 16));

      if (dragSelection) {
        final box = tester.getRect(moveHandle);
        final beforeDrag = snapshot();
        final saved = await core.saveDocument(canvasId: Uint8List(16));
        const dragBy = Offset(-120, 70);
        final inputStart = records.lines.length;
        final events = _DragEvents();
        tester.binding.addObserver(events);
        late final String held;
        try {
          await _gesture(tester, box.center, [
            for (var i = 1; i <= 60; i++) box.center + dragStep(dragBy, i / 60) * scale,
          ], events: events, beforeUp: () {
            phase('drag');
            held = snapshot();
          });
          for (var i = 0; i < 10; i++) {
            await tester.pump();
          }
        } finally {
          tester.binding.removeObserver(events);
        }
        phase('drop');
        expect(await core.saveDocument(canvasId: Uint8List(16)), isNot(saved));
        final end = tester.getRect(moveHandle).center;
        final dragged = (end - box.center) / scale;
        final inputs = records.lines.skip(inputStart).where((row) => row['kind'] == 'input').toList();
        String event(Map<String, Object?> row) => '${row['phase']}#${row['pointer']}(${row['x']},${row['y']})';
        final endpoints = inputs.isEmpty ? 'none' : '${event(inputs.first)} to ${event(inputs.last)}';
        final matching = [for (var i = 0; i <= 60; i++) if ((dragged - dragStep(dragBy, i / 60)).distance < 1.5) i];
        expect((dragged - dragEnd(dragBy)).distance, lessThan(1.5),
          reason: '$name selection delta=${coordinates(dragged)} pointer delta=${coordinates(dragEnd(dragBy))} '
            'handles original=${coordinates(original)} cloned=${coordinates(box.center)} dropped=${coordinates(end)} '
            'before $beforeDrag held $held after ${snapshot()} '
            'inputs=${inputs.length} $endpoints matching steps=$matching lifecycle/metrics=${events.changes}');
      }

      core.clearSelection();
      await tester.pump();
      expect(core.selectionCount(), 0);
      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      final pathLabel = write ? 'penAfterClone' : 'pan';
      final paths = <String, int>{};
      var participated = false;
      void observePath() {
        final presenter = tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
        final pathName = (presenter.presenter as FlutterPresenter).lastInkPathName;
        participated |= direct?.usedInLastPaint ?? false;
        paths[pathName] = (paths[pathName] ?? 0) + 1;
      }

      final pathStats = measureCpu ? measureCpuInk() : null;
      if (write) {
        final beforePen = core.debugSessionStats().strokeCount;
        await drag(
          const Offset(700, 400) * scale,
          const Offset(300, 200),
          90,
          kind: PointerDeviceKind.stylus,
          onFrame: observePath,
        );
        phase('pen after clone');
        expect(core.debugSessionStats().strokeCount, beforePen + BigInt.one, reason: '$name pen after clone');
      } else {
        mark = records.lines.length;
      }
      final writingInk = write ? pathStats?.call() : null;

      final unpanned = core.visibleTiles();
      const panBy = Offset(-200, -120);
      await drag(const Offset(960, 540) * scale, panBy, 60, buttons: kMiddleMouseButton,
        onFrame: write ? null : observePath);
      final measuredInk = write ? writingInk : pathStats?.call();
      phase('pan');
      final panned = shared(unpanned, core.visibleTiles());
      expect(panned, isNotNull, reason: 'tiles on screen before and after the pan moved together');
      expect((panned! - dragEnd(panBy)).distance, lessThan(1.5),
        reason: 'the ink moved ${coordinates(panned)}, the pointer ${coordinates(dragEnd(panBy))}');

      final zoomedFrom = core.zoomGauge().currentLog10;
      var zoomedTo = zoomedFrom;
      final wheel = TestPointer(9, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(wheel.hover(_start(tester, const Offset(960, 540) * scale)));
      for (var i = 0; i < 30; i++) {
        await tester.sendEventToBinding(wheel.scroll(Offset(0, i < 15 ? -20 : 20)));
        await tester.pump();
        zoomedTo = math.max(zoomedTo, core.zoomGauge().currentLog10);
      }
      phase('zoom');
      expect(zoomedTo, greaterThan(zoomedFrom + 0.3), reason: 'the wheel zoomed in');

      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      phase('zoom settle');
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 600)));
      await tester.pump();
      for (final p in phases) {
        p.recorded = p.rows.length;
        p.rows.removeWhere((row) => row['timing_status'] != 'matched' || row['raster_us'] == null);
        for (final row in p.rows) {
          if (row case {'build_us': final int b, 'queue_us': final int q, 'raster_us': final int r}) {
            row['frame_us'] = b + q + r;
          }
        }
      }
      final texture = direct?.texture;
      final platformStats = texture == null ? const <String, Object?>{} : await texture.platformStats();
      final renderer = _renderer(name, direct, participated, platformStats);
      if (measureCpu) {
        debugPrint('$name CPU reuse=${rendererOwner.reuseCpuInk} redraw=[$redrawInk] '
            '$pathLabel=[$measuredInk] ${pathLabel}Paths=$paths');
        expect(vello?.preferGpu, isFalse);
        expect(paths.keys, contains('cpuReadback'));
        expect(vello?.debugGpuDraws, 0);
      }
      if (resultsPath.isNotEmpty) {
        const timings = ['core_us', 'draw_us', 'build_us', 'queue_us', 'raster_us', 'frame_us',
          'build_start_us', 'build_finish_us', 'raster_start_us', 'raster_finish_us'];
        File('$resultsPath.frames').writeAsStringSync([
          for (final p in phases)
            for (final (i, row) in p.rows.indexed)
              '${jsonEncode({'scenario': name, 'renderer': renderer, 'phase': p.name, 'i': i, for (final k in timings) k: row[k]})}\n',
        ].join(), mode: FileMode.append);
      }
      final rows = [for (final p in phases) {'scenario': name, 'renderer': renderer, ...p.summary()}];
      final table = rows.map((r) => '${r['scenario']} ${r['phase']}: frames ${r['frames']} '
        'core p95 ${r['core_us_p95']} build p95 ${r['build_us_p95']} raster p95 ${r['raster_us_p95']} '
        'build+queue+raster p95 ${r['frame_us_p95']} '
        'cold core/build/raster/frame ${r['core_us_cold_max']}/${r['build_us_cold_max']}/${r['raster_us_cold_max']}'
        '/${r['frame_us_cold_max']} us');
      debugPrint(table.join('\n'));
      if (resultsPath.isNotEmpty) {
        File(resultsPath).writeAsStringSync('${rows.map(jsonEncode).join('\n')}\n', mode: FileMode.append);
      }
      final floatingStats = texture == null ? const <String, Object?>{} : await texture.floatingStats();
      debugPrint(
        '$name texture: opened=${texture?.opened} failure=${texture?.failure} recoveries=${texture?.recoveries} '
        'rendered=${texture?.rendered} late=${texture?.lateFrames} ${pathLabel}Paths=$paths '
        'platform=$platformStats floating=$floatingStats',
      );
      steady(phases, name, requiredPhases);
    } finally {
      await _unmount(tester, direct);
    }
  }

  if (const bool.fromEnvironment('PERF_OVERHEAD')) {
    testWidgets('overlay overhead on identical simulated handwriting', (tester) async {
      for (final overlay in [false, true]) {
        await seedStrokes(handwritingCount, 1);
        await run(tester, 'overlay=$overlay', seeded: handwritingCount, overlay: overlay, dragSelection: false);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  const writingScenes = [(handwritingCount, 0.45158), (handwritingCount, 1.0)];
  const scenes = [...writingScenes, if (stress) (100000, 0.45158), if (stress) (100000, 1.0)];
  for (final (count, zoom) in scenes) {
    final action = count == handwritingCount ? 'writing and dragging' : 'dragging';
    testWidgets('$count strokes at ${zoom}x stay inside a 120 Hz frame while $action', (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x';
      await run(tester, scenario, seeded: count);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final (count, zoom) in scenes) {
    final title = zoom == 0.45158
        ? '$count strokes dragged right after Clone stay inside a 120 Hz frame'
        : '$count strokes at ${zoom}x dragged right after Clone stay inside a 120 Hz frame';
    testWidgets(title, (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x drag right after clone';
      await run(tester, scenario, seeded: count, pumpsAfterClone: 1);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final (count, zoom) in writingScenes) {
    testWidgets('$count strokes at ${zoom}x stay inside a 120 Hz frame on the first stroke after Clone', (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x first stroke after clone';
      await run(tester, scenario, seeded: count, dragSelection: false);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  testWidgets('first and settled pixels after Clone match vectors without missing or doubled ink at 0.45158x and 1.0x', (tester) async {
    Future<ByteData> boundaryBytes(GlobalKey boundary, double ratio) async {
      final image = await (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary)
          .toImage(pixelRatio: ratio);
      try {
        return (await image.toByteData())!;
      } finally {
        image.dispose();
      }
    }

    Future<ByteData> referenceBytes(FlutterPresenter presenter, core.FrameOut frame, double ratio) async {
      final reference = presenter.createExportPresenter(decoded: presenter.embeds);
      try {
        final recorder = ui.PictureRecorder();
        reference.paintExportScreen(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio);
        final picture = recorder.endRecording();
        final ui.Image image;
        try {
          image = await picture.toImage((viewport.width * ratio).ceil(), (viewport.height * ratio).ceil());
        } finally {
          picture.dispose();
        }
        try {
          return (await image.toByteData())!;
        } finally {
          image.dispose();
        }
      } finally {
        reference.dispose();
      }
    }

    for (final zoom in [0.45158, 1.0]) {
      for (final dragSelection in [false, true]) {
        await seedStrokes(2000, zoom);
        final boundary = GlobalKey();
        final records = RunRecords();
        DirectVelloTiles? direct;
        try {
          var settings = const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
          await tester.pumpWidget(_canvasAt(
            CanvasScreen(
              inkLayer: false,
              records: records,
              settings: settings,
              onUpdateSettings: (next) async => settings = next,
            ),
            boundaryKey: boundary,
          ));
          await tester.pump();
          final surface = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
          CanvasPainter painter() => tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
          final presenter = painter().presenter as FlutterPresenter;
          final vello = presenter.vello;
          direct = vello is DirectVelloTiles ? vello : null;
          final texture = direct?.texture;
          final scale = _canvasScale(tester, boundary);
          await tester.tap(find.byTooltip('Select'));
          await tester.pump();
          await _lasso(tester, scale);
          expect(core.selectionCount(), 2000);
          final beforeClone = core.debugSessionStats().strokeCount;
          await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
          for (var i = 0; i < 20; i++) {
            await tester.pump();
          }
          expect(core.selectionCount(), 2000);
          expect(core.debugSessionStats().strokeCount, beforeClone + BigInt.from(2000));
          if (dragSelection) {
            final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
            final box = tester.getRect(moveHandle);
            await _gesture(tester, box.center, [
              for (var i = 1; i <= 20; i++) box.center + dragStep(const Offset(-120, 70), i / 20) * scale,
            ]);
            for (var i = 0; i < 10; i++) {
              await tester.pump();
            }
            final delta = (tester.getCenter(moveHandle) - box.center) / scale;
            expect((delta - dragEnd(const Offset(-120, 70))).distance, lessThan(1.5));
          }
          core.clearSelection();
          await tester.pump();
          expect(core.selectionCount(), 0);
          await tester.tap(find.byTooltip('Pen'));
          await tester.pump();
          core.setPenStyle(color: 0xff2e7d32, widthPx: 6);
          var participated = false;
          await _gesture(tester, const Offset(520, 320) * scale, [
            for (var i = 1; i <= 20; i++) Offset.lerp(const Offset(520, 320), const Offset(820, 520), i / 20)! * scale,
          ], kind: PointerDeviceKind.stylus, onFrame: () {
            participated |= direct?.usedInLastPaint ?? false;
          });
          await tester.pump();

          final firstDirect = direct?.usedInLastPaint ?? false;
          final ratio = tester.view.devicePixelRatio;
          final firstShown = await boundaryBytes(boundary, ratio);
          final firstRef = await referenceBytes(presenter, painter().frame, ratio);
          final firstDiff = _compareSample(firstShown, firstRef, ratio);
          final label = '${zoom}x drag=$dragSelection';
          final probe = _mode == 'off' && zoom == 0.45158 && dragSelection;
          void checkFirst() {
            expect(firstDiff.ink, greaterThan(1000), reason: '$label first ink');
            expect(firstDiff.greenInk, greaterThan(100), reason: '$label first green ink');
            expect(firstDiff.greenInterior, greaterThan(0), reason: '$label first green interior');
            expect(firstDiff.missingGreen, 0, reason: '$label first missing green interior');
            expect(firstDiff.far / firstDiff.ink, lessThan(0.01), reason: '$label first diff');
            expect(firstDiff.stray, lessThan(firstDiff.ink ~/ 100), reason: '$label first stray');
          }

          if (!probe) checkFirst();
          final firstPath = presenter.lastInkPathName;
          final firstTiles = painter().frame.tiles;

          if (_requireDirect) {
            expect(texture?.opened, isTrue, reason: '$label mode=$_mode failure=${texture?.failure}');
          }
          if (texture != null && texture.opened) {
            for (var i = 0; i < 200 && !(direct!.usedInLastPaint && texture.exactCovering); i++) {
              await tester.pump(const Duration(milliseconds: 10));
            }
            expect(direct!.usedInLastPaint, isTrue, reason: '$label settled texture');
            expect(texture.exactCovering, isTrue, reason: '$label settled exact');
            expect(direct.addedInk, isEmpty, reason: '$label settled addedInk');
            expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter), findsNothing,
              reason: '$label settled overlay');
          } else {
            for (var i = 0; i < 20; i++) {
              await tester.pump(const Duration(milliseconds: 20));
            }
          }

          final settledShown = await boundaryBytes(boundary, ratio);
          final stats = texture == null ? const <String, Object?>{} : await texture.platformStats();
          _renderer('$label firstDirect=$firstDirect', direct, participated || firstDirect, stats);
          final settledRef = await referenceBytes(presenter, painter().frame, ratio);
          final settledDiff = _compareSample(settledShown, settledRef, ratio);
          var comparable = false;
          if (probe) {
            final cache = vello!;
            final settledPath = presenter.lastInkPathName;
            bool sameScene(ByteData reference) {
              final tiles = painter().frame.tiles;
              return firstTiles.isNotEmpty && tiles.length == firstTiles.length &&
                  tiles.indexed.every((pair) => pair.$2.id == firstTiles[pair.$1].id &&
                      pair.$2.transform == firstTiles[pair.$1].transform) &&
                  tester.view.devicePixelRatio == ratio && _inputScale(_root(tester).size) == scale &&
                  listEquals(Uint8List.sublistView(firstRef), Uint8List.sublistView(reference));
            }

            final sameSettled = sameScene(settledRef);
            debugPrint('$label first path=$firstPath $firstDiff settled path=$settledPath $settledDiff '
                'sameScene=$sameSettled bytes=${cache.bytes} pending=${cache.debugPending} ready=${cache.ready}');
            Future<void> drain() async {
              for (var i = 0; i < 200 && (cache.debugPending != 0 || cache.moving); i++) {
                await tester.pump(const Duration(milliseconds: 10));
              }
            }

            await drain();
            final warmDraws = cache.debugDraws;
            coreChanged(tester);
            await tester.pump();
            final warmShown = await boundaryBytes(boundary, ratio);
            final warmRef = await referenceBytes(presenter, painter().frame, ratio);
            final sameWarm = sameScene(warmRef);
            final warmDiff = _compareSample(warmShown, firstRef, ratio);
            final warmPath = presenter.lastInkPathName;
            final warmReady = cache.ready;
            final warmBytes = cache.bytes;
            debugPrint('$label warm path=$warmPath $warmDiff sameScene=$sameWarm draws=${cache.debugDraws - warmDraws} '
                'bytes=$warmBytes pending=${cache.debugPending} ready=$warmReady');
            if (sameSettled && sameWarm && cache.debugDraws > warmDraws && warmReady > 0 && warmBytes > 0 &&
                cache.debugPending == 0 && !cache.moving) {
              for (final rank in Kept.values) {
                cache.letGo(rank, cache.bytes);
              }
              final remaining = cache.bytes;
              final jobs = cache.debugJobs;
              coreChanged(tester);
              await tester.pump();
              await drain();
              final draws = cache.debugDraws;
              coreChanged(tester);
              await tester.pump();
              final coldShown = await boundaryBytes(boundary, ratio);
              final coldRef = await referenceBytes(presenter, painter().frame, ratio);
              final sameCold = sameScene(coldRef);
              final coldDiff = _compareSample(coldShown, firstRef, ratio);
              comparable = sameCold && presenter.lastInkPathName == warmPath && remaining == 0 &&
                  cache.debugJobs > jobs && cache.debugDraws > draws &&
                  cache.ready == warmReady && cache.debugPending == 0 && !cache.moving;
              debugPrint('$label cold path=${presenter.lastInkPathName} $coldDiff sameScene=$sameCold '
                  'bytes=$warmBytes->$remaining->${cache.bytes} jobs=${cache.debugJobs - jobs} '
                  'draws=${cache.debugDraws - draws} ready=$warmReady->${cache.ready} '
                  'pending=${cache.debugPending} comparable=$comparable');
            }
            checkFirst();
          }
          expect(settledDiff.greenInk, greaterThan(100), reason: '$label settled green ink');
          expect(settledDiff.greenInterior, greaterThan(0), reason: '$label settled green interior');
          expect(settledDiff.missingGreen, 0, reason: '$label settled missing green interior');
          expect(settledDiff.far / settledDiff.ink, lessThan(0.01), reason: '$label settled diff');
          expect(settledDiff.stray, lessThan(settledDiff.ink ~/ 100), reason: '$label settled stray');
          final transition = _compareSample(firstShown, settledShown, ratio);
          expect(transition.far / transition.ink, lessThan(0.01), reason: '$label transition diff');
          if (probe) expect(comparable, isTrue, reason: '$label cold reraster must match the warm scene');
        } finally {
          try {
            core.setPenStyle(color: 0xff000000, widthPx: 3);
          } finally {
            await _unmount(tester, direct);
          }
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  if (realCanvas.isNotEmpty) {
    for (final pumps in [20, 1]) {
      testWidgets('saved canvas $realCanvas, $pumps frames between Clone and the drag', (tester) async {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await core.openDocument(bytes: File(realCanvas).readAsBytesSync());
        final scenario = pumps == 1 ? 'saved drag right after clone' : 'saved';
        await run(tester, scenario, pumpsAfterClone: pumps);
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }
}
