import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:canvelis/canvas/render/flutter_presenter.dart' show CanvasPainter;
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart' show coreChanged;
import 'canvas_core_benchmark.dart' show handwritingCount, steadyInkPhases;

const realCanvas = String.fromEnvironment('PERF_CANVAS');
const resultsPath = String.fromEnvironment('PERF_OUT');
const stress = bool.fromEnvironment('PERF_STRESS');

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

Offset dragStep(Offset by, double t) => Offset(by.dx * t, by.dy * t + math.sin(t * 12) * 20);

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

  Future<void> run(WidgetTester tester, String name, {int? seeded, int pumpsAfterClone = 20}) async {
    tester.view.physicalSize = viewport * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final records = RunRecords();
    final phases = <Phase>[];
    final requiredPhases = steadyInkPhases(seeded);
    var mark = 0;
    void phase(String label) {
      final rows = records.lines.skip(mark).where((line) => line['kind'] == 'frame').toList();
      mark = records.lines.length;
      phases.add(Phase(label, rows));
    }

    Future<TestGesture> hold(Offset from, Offset by, int steps,
        {PointerDeviceKind kind = PointerDeviceKind.mouse, int buttons = kPrimaryButton, _DragEvents? events}) async {
      final gesture = await tester.startGesture(from, kind: kind, buttons: buttons);
      await tester.pump();
      for (var i = 1; i <= steps; i++) {
        events?.step = i;
        await gesture.moveTo(from + dragStep(by, i / steps));
        await tester.pump();
      }
      return gesture;
    }

    Future<void> drag(Offset from, Offset by, int steps,
        {PointerDeviceKind kind = PointerDeviceKind.mouse, int buttons = kPrimaryButton}) async {
      await (await hold(from, by, steps, kind: kind, buttons: buttons)).up();
      await tester.pump();
    }

    var settings = const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
    await tester.pumpWidget(MaterialApp(home: Align(alignment: Alignment.topLeft,
      child: SizedBox.fromSize(size: viewport, child: CanvasScreen(inkLayer: false, records: records,
        settings: settings, onUpdateSettings: (next) async => settings = next),
    ))));
    await tester.pump();
    final before = await savedBytes();
    phase('open');

    for (var i = 0; i < 30; i++) {
      coreChanged(tester);
      await tester.pump();
    }
    phase('no-input redraw');

    var drawn = before;
    if (requiredPhases.contains('pen')) {
      await drag(const Offset(900, 520), const Offset(260, 90), 90, kind: PointerDeviceKind.stylus);
      phase('pen');
      drawn = await savedBytes();
      expect(drawn, greaterThan(before));
    }

    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    final ring = [lassoArea.topLeft, lassoArea.topRight, lassoArea.bottomRight, lassoArea.bottomLeft,
      lassoArea.topLeft.translate(0, 1)];
    final lasso = await tester.startGesture(ring.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (var i = 1; i < ring.length; i++) {
      for (var step = 1; step <= 8; step++) {
        await lasso.moveTo(Offset.lerp(ring[i - 1], ring[i], step / 8)!);
        await tester.pump();
      }
    }
    await lasso.up();
    await tester.pump();
    phase('lasso');
    final selected = core.selectionCount();
    if (seeded != null) {
      final total = seeded + (requiredPhases.contains('pen') ? 1 : 0);
      expect(selected, inInclusiveRange(seeded, total), reason: 'the lasso takes every seeded stroke');
    } else {
      expect(selected, greaterThan(1000), reason: 'the lasso takes the canvas in bulk');
    }

    final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
    final surface = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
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
    expect(await savedBytes(), greaterThan(drawn + selected * 16));

    final box = tester.getRect(moveHandle);
    final beforeDrag = snapshot();
    final saved = await core.saveDocument(canvasId: Uint8List(16));
    const dragBy = Offset(-120, 70);
    final inputStart = records.lines.length;
    final events = _DragEvents();
    tester.binding.addObserver(events);
    final String held;
    try {
      final moving = await hold(box.center, dragBy, 60, events: events);
      phase('drag');
      held = snapshot();
      await moving.up();
      for (var i = 0; i < 10; i++) {
        await tester.pump();
      }
    } finally {
      tester.binding.removeObserver(events);
    }
    phase('drop');
    expect(await core.saveDocument(canvasId: Uint8List(16)), isNot(saved));
    final end = tester.getRect(moveHandle).center;
    final dragged = end - box.center;
    final inputs = records.lines.skip(inputStart).where((row) => row['kind'] == 'input').toList();
    String event(Map<String, Object?> row) => '${row['phase']}#${row['pointer']}(${row['x']},${row['y']})';
    final endpoints = inputs.isEmpty ? 'none' : '${event(inputs.first)} to ${event(inputs.last)}';
    final matching = [for (var i = 0; i <= 60; i++) if ((dragged - dragStep(dragBy, i / 60)).distance < 1.5) i];
    expect((dragged - dragEnd(dragBy)).distance, lessThan(1.5),
      reason: '$name selection delta=${coordinates(dragged)} pointer delta=${coordinates(dragEnd(dragBy))} '
        'handles original=${coordinates(original)} cloned=${coordinates(box.center)} dropped=${coordinates(end)} '
        'before $beforeDrag held $held after ${snapshot()} '
        'inputs=${inputs.length} $endpoints matching steps=$matching lifecycle/metrics=${events.changes}');

    core.clearSelection();
    await tester.pump();
    expect(core.selectionCount(), 0);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    if (requiredPhases.contains('pen after clone')) {
      await drag(const Offset(700, 400), const Offset(300, 200), 90, kind: PointerDeviceKind.stylus);
      phase('pen after clone');
    } else {
      mark = records.lines.length;
    }

    final unpanned = core.visibleTiles();
    const panBy = Offset(-200, -120);
    await drag(const Offset(960, 540), panBy, 60, buttons: kMiddleMouseButton);
    phase('pan');
    final panned = shared(unpanned, core.visibleTiles());
    expect(panned, isNotNull, reason: 'tiles on screen before and after the pan moved together');
    expect((panned! - dragEnd(panBy)).distance, lessThan(1.5),
      reason: 'the ink moved ${coordinates(panned)}, the pointer ${coordinates(dragEnd(panBy))}');

    final zoomedFrom = core.zoomGauge().currentLog10;
    var zoomedTo = zoomedFrom;
    final wheel = TestPointer(9, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(wheel.hover(const Offset(960, 540)));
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
    if (resultsPath.isNotEmpty) {
      const timings = ['core_us', 'build_us', 'queue_us', 'raster_us', 'frame_us',
        'build_start_us', 'build_finish_us', 'raster_start_us', 'raster_finish_us'];
      File('$resultsPath.frames').writeAsStringSync([
        for (final p in phases)
          for (final (i, row) in p.rows.indexed)
            '${jsonEncode({'scenario': name, 'phase': p.name, 'i': i, for (final k in timings) k: row[k]})}\n',
      ].join(), mode: FileMode.append);
    }
    final rows = [for (final p in phases) {'scenario': name, ...p.summary()}];
    final table = rows.map((r) => '${r['scenario']} ${r['phase']}: frames ${r['frames']} '
      'core p95 ${r['core_us_p95']} build p95 ${r['build_us_p95']} raster p95 ${r['raster_us_p95']} '
      'build+queue+raster p95 ${r['frame_us_p95']} '
      'cold core/build/raster/frame ${r['core_us_cold_max']}/${r['build_us_cold_max']}/${r['raster_us_cold_max']}'
      '/${r['frame_us_cold_max']} us');
    debugPrint(table.join('\n'));
    if (resultsPath.isNotEmpty) {
      File(resultsPath).writeAsStringSync('${rows.map(jsonEncode).join('\n')}\n', mode: FileMode.append);
    }
    await tester.pumpWidget(const SizedBox.shrink());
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

  for (final (count, zoom) in [(10000, 0.45158), (10000, 1.0), if (stress) (100000, 0.45158), if (stress) (100000, 1.0)]) {
    final action = count == handwritingCount ? 'writing and dragging' : 'dragging';
    testWidgets('$count strokes at ${zoom}x stay inside a 120 Hz frame while $action', (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x';
      await run(tester, scenario, seeded: count);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final count in [10000, if (stress) 100000]) {
    testWidgets('$count strokes dragged right after Clone stay inside a 120 Hz frame', (tester) async {
      await seedStrokes(count, 0.45158);
      final scenario = '$count@0.45158x drag right after clone';
      await run(tester, scenario, seeded: count, pumpsAfterClone: 1);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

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
