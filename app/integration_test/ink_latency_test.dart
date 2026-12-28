import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart'
    show CanvasPainter, FlutterPresenter, RecordingPainter, ScreenExport;
import 'package:canvelis/canvas/render/vello_texture.dart' show DirectVelloTiles, VelloGlCollector;
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart' show coreChanged;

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

Widget _canvasAt(Widget child, {Key? boundaryKey}) => OverflowBox(
  alignment: Alignment.topLeft,
  minWidth: 0,
  maxWidth: viewport.width,
  minHeight: 0,
  maxHeight: viewport.height,
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(size: viewport),
      child: RepaintBoundary(
        key: boundaryKey,
        child: SizedBox.fromSize(
          size: viewport,
          child: VelloGlCollector(child: MaterialApp(home: child)),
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

({int ink, int far, int stray, int greenInk}) _compareSample(
  ByteData shown,
  ByteData reference,
  double ratio, {
  Rect area = const Rect.fromLTRB(320, 200, 1280, 880),
}) {
  final width = (viewport.width * ratio).round();
  final paper = reference.getUint32(0);
  var ink = 0;
  var far = 0;
  var stray = 0;
  var greenInk = 0;
  for (var y = (area.top * ratio).round(); y < (area.bottom * ratio).round(); y++) {
    for (var x = (area.left * ratio).round(); x < (area.right * ratio).round(); x++) {
      final i = (y * width + x) * 4;
      final ref = reference.getUint32(i);
      final actual = shown.getUint32(i);
      final gap = _channelGap(actual, ref);
      if (_channelGap(ref, paper) > 64) {
        ink++;
        if (gap > 64) far++;
        final r = (ref >> 24) & 0xff;
        final g = (ref >> 16) & 0xff;
        final b = (ref >> 8) & 0xff;
        if (g > r + 40 && g > b + 40) greenInk++;
      } else if (gap > 64) {
        stray++;
      }
    }
  }
  return (ink: ink, far: far, stray: stray, greenInk: greenInk);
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

  Future<List<Phase>> run(
    WidgetTester tester,
    String name, {
    int? seeded,
    int pumpsAfterClone = 20,
    bool dragSelection = true,
  }) async {
    final records = RunRecords();
    final phases = <Phase>[];
    var mark = 0;
    void phase(String label) {
      final rows = records.lines.skip(mark).where((line) => line['kind'] == 'frame').toList();
      mark = records.lines.length;
      phases.add(Phase(label, rows));
    }

    Future<TestGesture> hold(Offset from, Offset by, int steps,
        {PointerDeviceKind kind = PointerDeviceKind.mouse,
        int buttons = kPrimaryButton,
        _DragEvents? events,
        void Function()? onFrame}) async {
      final gesture = await tester.startGesture(from, kind: kind, buttons: buttons);
      await tester.pump();
      onFrame?.call();
      for (var i = 1; i <= steps; i++) {
        events?.step = i;
        await gesture.moveTo(from + dragStep(by, i / steps));
        await tester.pump();
        onFrame?.call();
      }
      return gesture;
    }

    Future<void> drag(Offset from, Offset by, int steps,
        {PointerDeviceKind kind = PointerDeviceKind.mouse,
        int buttons = kPrimaryButton,
        void Function()? onFrame}) async {
      await (await hold(from, by, steps, kind: kind, buttons: buttons, onFrame: onFrame)).up();
      await tester.pump();
      onFrame?.call();
    }

    var settings = const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
    await tester.pumpWidget(_canvasAt(CanvasScreen(
      inkLayer: false,
      records: records,
      settings: settings,
      onUpdateSettings: (next) async => settings = next,
    )));
    await tester.pump();
    final before = await savedBytes();
    phase('open');

    for (var i = 0; i < 30; i++) {
      coreChanged(tester);
      await tester.pump();
    }
    phase('no-input redraw');

    await drag(const Offset(900, 520), const Offset(260, 90), 90, kind: PointerDeviceKind.stylus);
    phase('pen');
    final drawn = await savedBytes();
    expect(drawn, greaterThan(before));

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
      expect(selected, inInclusiveRange(seeded, seeded + 1), reason: 'the lasso takes every seeded stroke');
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

    if (dragSelection) {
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
    }

    core.clearSelection();
    await tester.pump();
    expect(core.selectionCount(), 0);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    final penAfterClonePaths = <String, int>{};
    await drag(
      const Offset(700, 400),
      const Offset(300, 200),
      90,
      kind: PointerDeviceKind.stylus,
      onFrame: () {
        final presenter = tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
        final pathName = (presenter.presenter as FlutterPresenter).lastInkPathName;
        penAfterClonePaths[pathName] = (penAfterClonePaths[pathName] ?? 0) + 1;
      },
    );
    phase('pen after clone');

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
    final painter = tester.widget<CustomPaint>(surface).painter! as CanvasPainter;
    final vello = (painter.presenter as FlutterPresenter).vello;
    final direct = vello is DirectVelloTiles ? vello : null;
    final texture = direct?.texture;
    final platformStats = texture == null ? const <String, Object?>{} : await texture.platformStats();
    final floatingStats = texture == null ? const <String, Object?>{} : await texture.floatingStats();
    debugPrint(
      '$name texture: opened=${texture?.opened} failure=${texture?.failure} recoveries=${texture?.recoveries} '
      'rendered=${texture?.rendered} late=${texture?.lateFrames} penAfterClonePaths=$penAfterClonePaths '
      'platform=$platformStats floating=$floatingStats',
    );
    await texture?.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    return phases;
  }

  void steady(List<Phase> phases, String scenario, {bool dragSelection = true}) {
    for (final name in ['no-input redraw', 'pen', if (dragSelection) 'drag', 'pen after clone']) {
      final p = phases.firstWhere((p) => p.name == name);
      final timed = p.field('frame_us');
      expect(timed.length, greaterThanOrEqualTo(20), reason: '$scenario $name: only ${timed.length} steady frames timed');
      expect(timed.length, greaterThanOrEqualTo((0.9 * (p.recorded - coldFrames)).ceil()),
        reason: '$scenario $name: ${timed.length} of ${p.recorded - coldFrames} steady frames matched their timings');
      expect(percentile(timed, 0.95), lessThanOrEqualTo(steadyFrameUsP95),
        reason: '$scenario $name build+queue+raster p95');
    }
  }

  for (final (count, zoom) in [(10000, 0.45158), (10000, 1.0), if (stress) (100000, 0.45158), if (stress) (100000, 1.0)]) {
    testWidgets('$count strokes at ${zoom}x stay inside a 120 Hz frame while writing and dragging', (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x';
      steady(await run(tester, scenario, seeded: count), scenario);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final (count, zoom) in [(10000, 0.45158), (10000, 1.0), if (stress) (100000, 0.45158), if (stress) (100000, 1.0)]) {
    final title = zoom == 0.45158
        ? '$count strokes dragged right after Clone stay inside a 120 Hz frame'
        : '$count strokes at ${zoom}x dragged right after Clone stay inside a 120 Hz frame';
    testWidgets(title, (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x drag right after clone';
      steady(await run(tester, scenario, seeded: count, pumpsAfterClone: 1), scenario);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final (count, zoom) in [(10000, 0.45158), (10000, 1.0)]) {
    testWidgets('$count strokes at ${zoom}x stay inside a 120 Hz frame on the first stroke after Clone', (tester) async {
      await seedStrokes(count, zoom);
      final scenario = '$count@${zoom}x first stroke after clone';
      steady(await run(tester, scenario, seeded: count, dragSelection: false), scenario, dragSelection: false);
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
        final image = await picture.toImage((viewport.width * ratio).round(), (viewport.height * ratio).round());
        picture.dispose();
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
        final direct = vello is DirectVelloTiles ? vello : null;
        final texture = direct?.texture;
        try {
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
          await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
          for (var i = 0; i < 20; i++) {
            await tester.pump();
          }
          if (dragSelection) {
            final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
            final box = tester.getRect(moveHandle);
            final moving = await tester.startGesture(box.center, kind: PointerDeviceKind.mouse, buttons: kPrimaryButton);
            await tester.pump();
            for (var i = 1; i <= 20; i++) {
              await moving.moveTo(box.center + dragStep(const Offset(-120, 70), i / 20));
              await tester.pump();
            }
            await moving.up();
            for (var i = 0; i < 10; i++) {
              await tester.pump();
            }
          }
          core.clearSelection();
          await tester.pump();
          await tester.tap(find.byTooltip('Pen'));
          await tester.pump();
          core.setPenStyle(color: 0xff2e7d32, widthPx: 6);
          final pen = await tester.startGesture(const Offset(520, 320), kind: PointerDeviceKind.stylus, buttons: kPrimaryButton);
          await tester.pump();
          for (var i = 1; i <= 20; i++) {
            await pen.moveTo(Offset.lerp(const Offset(520, 320), const Offset(820, 520), i / 20)!);
            await tester.pump();
          }
          await pen.up();
          await tester.pump();

          final ratio = tester.view.devicePixelRatio;
          final firstShown = await boundaryBytes(boundary, ratio);
          final firstRef = await referenceBytes(presenter, painter().frame, ratio);
          final firstDiff = _compareSample(firstShown, firstRef, ratio);
          final label = '${zoom}x drag=$dragSelection';
          expect(firstDiff.ink, greaterThan(1000), reason: '$label first ink');
          expect(firstDiff.greenInk, greaterThan(100), reason: '$label first green ink');
          expect(firstDiff.far / firstDiff.ink, lessThan(0.01), reason: '$label first diff');
          expect(firstDiff.stray, lessThan(firstDiff.ink ~/ 100), reason: '$label first stray');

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
          final settledRef = await referenceBytes(presenter, painter().frame, ratio);
          final settledDiff = _compareSample(settledShown, settledRef, ratio);
          expect(settledDiff.greenInk, greaterThan(100), reason: '$label settled green ink');
          expect(settledDiff.far / settledDiff.ink, lessThan(0.01), reason: '$label settled diff');
          expect(settledDiff.stray, lessThan(settledDiff.ink ~/ 100), reason: '$label settled stray');
          final transition = _compareSample(firstShown, settledShown, ratio);
          expect(transition.far / transition.ink, lessThan(0.01), reason: '$label transition diff');
        } finally {
          core.setPenStyle(color: 0xff000000, widthPx: 3);
          await texture?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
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
        steady(await run(tester, scenario, pumpsAfterClone: pumps), scenario);
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }
}
