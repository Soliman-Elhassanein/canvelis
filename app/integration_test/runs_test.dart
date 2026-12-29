import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'stroke_replay.dart';

double distanceToSegment(Offset point, Offset a, Offset b) {
  final delta = b - a;
  if (delta.distanceSquared == 0) return (point - a).distance;
  final offset = point - a;
  final t = ((offset.dx * delta.dx + offset.dy * delta.dy) /
    delta.distanceSquared).clamp(0.0, 1.0);
  return (point - (a + delta * t)).distance;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final runs = <String, String>{};
  setUpAll(() async => RustLib.init());

  test('seeded replay spreads fresh bounded walks across each canvas size', () {
    for (final size in [const Size(375, 812), const Size(1024, 768),
        const Size(1440, 900)]) {
      final bounds = Rect.fromLTRB(12, 120, size.width - 12, size.height - 12);
      final strokes = List.generate(60, (i) => replayStroke(42, bounds, i));
      expect(strokes.map((points) => points.first).toSet(), hasLength(60));
      expect(strokes.take(30).map((points) => (
        ((points.first.dx - bounds.left) / bounds.width * 6).floor(),
        ((points.first.dy - bounds.top) / bounds.height * 5).floor(),
      )).toSet(), hasLength(30));
      for (var i = 0; i < strokes.length; i++) {
        final points = strokes[i];
        expect(points, replayStroke(42, bounds, i));
        expect(points.length, replaySamples(42, i));
        expect(points.every(bounds.contains), isTrue);
        final steps = List.generate(points.length - 1,
          (j) => (points[j + 1] - points[j]).distance);
        expect(steps.any((step) => step == 0), isTrue);
        expect(steps.every((step) => step == 0 ||
          (step >= 3 - 1e-9 && step <= 6 + 1e-9)), isTrue);
      }
    }
  });

  testWidgets('30 second deep zoom round trip and hidden strokes', (tester) async {
    const viewport = Size(1440, 900);
    core.loadScene(seed: BigInt.from(42), strokes: 10000);
    final records = RunRecords();
    await tester.pumpWidget(OverflowBox(
      alignment: Alignment.topLeft,
      minWidth: viewport.width,
      maxWidth: viewport.width,
      minHeight: viewport.height,
      maxHeight: viewport.height,
      child: Builder(builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(size: viewport),
        child: MaterialApp(home: CanvasScreen(inkLayer: false, records: records)),
      )),
    ));
    final canvas = find.byWidgetPredicate((widget) => widget is CustomPaint &&
      widget.painter is CanvasPainter);
    final size = tester.getSize(canvas);
    final surface = ui.PlatformDispatcher.instance.view(id: tester.view.viewId)!.physicalSize;
    expect(tester.view.physicalSize, surface, reason: 'Keep the Flutter view at the native compositor size');
    expect(size, viewport);
    expect(tester.getTopLeft(canvas), Offset.zero);
    final center = size.center(Offset.zero);
    final refresh = tester.view.display.refreshRate > 0 ? tester.view.display.refreshRate
      : double.tryParse(const String.fromEnvironment('REFRESH_HZ')) ?? 0;
    expect(refresh, greaterThan(0));
    final interval = Duration(microseconds: (1000000 / refresh).round());
    final halfFrames = (15 * refresh).round();
    final visited = <int>{0};
    final initial = (tester.widget<CustomPaint>(canvas).painter! as CanvasPainter).frame;
    expect(initial.tiles, isNotEmpty);
    records.lines.last.addAll({'depth': '1', 'first_use': 'first_depth',
      'run_phase': 'zoom_trip'});

    Future<core.FrameOut> pumpFrame(Duration duration, String depth, String phase,
        {bool first = false, int? hiddenStrokes}) async {
      final start = records.lines.length;
      coreChanged(tester);
      await tester.pump(duration);
      final frame = (tester.widget<CustomPaint>(canvas).painter! as CanvasPainter).frame;
      final frames = records.lines.skip(start).where((line) => line['kind'] == 'frame');
      expect(frames, isNotEmpty);
      for (final line in frames) {
        line.addAll({'depth': depth, 'run_phase': phase,
          'visible_tiles': frame.tiles.length,
          'active_outline_values': frame.activeMesh.outlinePoints.length,
          'active_indices': frame.activeMesh.indices.length,
          'hidden_strokes': ?hiddenStrokes});
      }
      if (first) frames.first['first_use'] = 'first_depth';
      return frame;
    }

    var previousScale = 1.0;
    for (var i = 1; i <= halfFrames * 2; i++) {
      final step = i <= halfFrames ? i : halfFrames * 2 - i;
      final scale = math.pow(10.0, 100 * step / halfFrames).toDouble();
      core.zoomAt(x: center.dx, y: center.dy, factor: scale / previousScale);
      previousScale = scale;
      final duration = Duration(microseconds:
        (30000000 * i ~/ (halfFrames * 2)) -
        (30000000 * (i - 1) ~/ (halfFrames * 2)));
      await pumpFrame(duration, scale.toStringAsExponential(), 'zoom_trip',
        first: visited.add(step));
    }
    expect(visited, hasLength(halfFrames + 1));
    final returned = (tester.widget<CustomPaint>(canvas).painter! as CanvasPainter).frame;
    var tripError = 0.0;
    for (final tile in initial.tiles) {
      final matches = returned.tiles.where((other) => other.id == tile.id);
      if (matches.isEmpty) {
        tripError = double.infinity;
        break;
      }
      final before = tile.transform;
      final after = matches.single.transform;
      tripError = math.max(tripError,
        Offset(after.translateX - before.translateX,
          after.translateY - before.translateY).distance +
        (after.scale - before.scale).abs() * size.longestSide);
    }
    final common = records.metadata(refreshHz: refresh, prediction: false);
    records.check(common: common, name: 'zoom_trip', depth: '1', errorPx: tripError);

    core.loadScene(seed: BigInt.from(42), strokes: 0);
    var count = 0;
    for (final target in [0, 100, 1000, 10000]) {
      if (target > count) {
        core.zoomAt(x: center.dx, y: center.dy, factor: 1e100);
        await pumpFrame(interval, '1e100', 'deep_strokes');
        for (var i = count; i < target; i++) {
          final x = size.width * (0.25 + (i % 20) / 40);
          final y = size.height * (0.25 + (i % 17) / 34);
          core.pointerDown(id: BigInt.one, x: x, y: y, tUs: BigInt.zero);
          core.pointerMove(id: BigInt.one, x: x + 10, y: y + 5,
            tUs: BigInt.from(10000));
          core.pointerUp(id: BigInt.one, tUs: BigInt.from(20000));
        }
        final deep = await pumpFrame(interval, '1e100', 'deep_strokes');
        expect(deep.tiles, isNotEmpty);
        core.zoomAt(x: center.dx, y: center.dy, factor: 1e-100);
        count = target;
      }
      for (var i = 0; i < refresh.ceil(); i++) {
        final frame = await pumpFrame(interval, '1', 'hidden_strokes',
          hiddenStrokes: count);
        expect(frame.tiles, isEmpty,
          reason: '$count deep strokes must add no drawing work at 1x');
        expect(frame.activeMesh.outlinePoints, isEmpty);
        expect(frame.activeMesh.indices, isEmpty);
      }
    }
    await records.export(pump: (delay) async {
      await tester.runAsync(() => Future<void>.delayed(delay));
      await tester.pump();
    });
    runs['deep_zoom'] = records.jsonLines();
    binding.reportData = {'runs': runs};
    expect(tripError, lessThanOrEqualTo(0.5));
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final prediction in [false, true]) {
    testWidgets('seed 42 cold and 60 second warmed replay prediction=$prediction',
      (tester) async {
      core.loadScene(seed: BigInt.from(42), strokes: 10000);
      final cold = RunRecords();
      await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, records: cold)));
      await tester.pump();
      if (prediction) {
        await tester.tap(find.byTooltip('Pen'));
        await tester.pump();
        await tester.tap(find.byTooltip('Pen settings'));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('tool-prediction-switch')));
        await tester.pump();
        await tester.tap(find.byTooltip('Close presets'));
        await tester.pump(const Duration(milliseconds: 250));
      }
      final canvas = find.byWidgetPredicate((widget) => widget is CustomPaint &&
        widget.painter is CanvasPainter);
      final size = tester.getSize(canvas);
      final origin = tester.getTopLeft(canvas);
      final toolbar = find.descendant(
        of: find.byType(CanvasTopBar),
        matching: find.byType(Material),
      ).first;
      final bounds = Rect.fromLTRB(80,
        tester.getBottomLeft(toolbar).dy - origin.dy + 12,
        size.width - 12, size.height - 12);
      final refresh = tester.view.display.refreshRate > 0 ? tester.view.display.refreshRate
      : double.tryParse(const String.fromEnvironment('REFRESH_HZ')) ?? 0;
      expect(refresh, greaterThan(0), reason: 'Replay needs a reported frame interval');
      final interval = Duration(microseconds: (1000000 / refresh).round());
      final predictionErrors = <double>[];

      Future<void> export(String name, RunRecords records) async {
        await records.export(pump: (delay) async {
          await tester.runAsync(() => Future<void>.delayed(delay));
          await tester.pump();
        });
        runs[name] = records.jsonLines();
        binding.reportData = {'runs': runs};
      }

      Future<void> stroke(List<Offset> points, int id, RunRecords records) async {
        final start = records.lines.length;
        final kind = [PointerDeviceKind.stylus, PointerDeviceKind.touch,
          PointerDeviceKind.mouse][id % 3];
        final pacer = ReplayPacer();
        final gesture = await tester.startGesture(origin + points.first,
          pointer: id + 1, kind: kind);
        await tester.pump();
        for (var i = 1; i < points.length; i++) {
          await pacer.beforeSample(i);
          await gesture.moveTo(origin + points[i], timeStamp: replayTime(i));
          await tester.pump();
          if (i + 1 < points.length) {
            final painter = tester.widget<CustomPaint>(canvas).painter! as CanvasPainter;
            final activeTip = painter.frame.activeTip;
            if (activeTip != null) {
              final tip = Offset(activeTip.x, activeTip.y);
              final error = distanceToSegment(tip, points[i], points[i + 1]);
              expect(error.isFinite, isTrue);
              predictionErrors.add(error);
              if (!prediction) expect(error, lessThanOrEqualTo(0.5));
              records.check(common: records.metadata(refreshHz: refresh,
                prediction: prediction), name: 'draw', depth: '1',
                predictionErrorPx: error);
            }
          }
        }
        await pacer.beforeSample(points.length);
        await gesture.up(timeStamp: replayTime(points.length));
        await tester.pump();
        for (final row in records.lines.skip(start)) {
          row['duration'] = replayDuration(id);
          row['stroke_index'] = id;
        }
      }

      await stroke(replayStroke(42, bounds, 0), 0, cold);
      await export('cold_prediction_$prediction', cold);
      await tester.pumpWidget(const SizedBox.shrink());
      final records = RunRecords();
      await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, records: records)));
      await tester.pump();
      if (prediction) {
        await tester.tap(find.byTooltip('Pen'));
        await tester.pump();
        await tester.tap(find.byTooltip('Pen settings'));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('tool-prediction-switch')));
        await tester.pump();
        await tester.tap(find.byTooltip('Close presets'));
        await tester.pump(const Duration(milliseconds: 250));
      }
      final warmed = Stopwatch()..start();
      for (var i = 0; i < replayActions; i++) {
        await stroke(replayStroke(42, bounds, i), i, records);
      }
      var nextStroke = replayActions;
      while (warmed.elapsed < const Duration(seconds: 60)) {
        await stroke(replayStroke(42, bounds, nextStroke), nextStroke, records);
        nextStroke++;
      }
      for (var i = 0; i < 15; i++) {
        final pan = await tester.startGesture(origin + size.center(Offset.zero),
          kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
        await pan.moveBy(const Offset(8, 3));
        await tester.pump(interval);
        await pan.up();
        binding.handlePointerEvent(PointerScrollEvent(
          position: origin + size.center(Offset.zero),
          scrollDelta: Offset(0, i.isEven ? -20 : 20)));
        await tester.pump(interval);
      }
      final interrupted = await tester.startGesture(
        origin + replayStroke(42, bounds, nextStroke).first);
      await interrupted.moveBy(const Offset(5, 5));
      await tester.pump(interval);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await interrupted.up();
      await tester.pump(interval);
      final painter = tester.widget<CustomPaint>(canvas).painter! as CanvasPainter;
      expect(painter.frame.activeMesh.outlinePoints, isEmpty);
      expect(painter.frame.activeMesh.indices, isEmpty);

      final frames = records.lines.where((r) => r['kind'] == 'frame').toList();
      final inputs = records.lines.where((r) => r['kind'] == 'input').toList();
      expect(frames.any((r) => r['samples'] == 0), isTrue);
      expect(inputs.map((r) => r['input_id']).toSet().length, inputs.length);
      for (final input in inputs) {
        final arrival = input['arrival_us'] as int;
        final first = frames.firstWhere((r) => (r['cutoff_us'] as int) >= arrival);
        expect(input['frame_id'], first['frame_id']);
        expect(input['wait_us'], (first['cutoff_us'] as int) - arrival);
      }
      expect(frames.fold<int>(0, (sum, r) => sum + (r['samples'] as int)), inputs.length);
      expect(predictionErrors, isNotEmpty);
      if (prediction) expect(predictionErrors.any((error) => error > 0.5), isTrue);
      await export('warmed_prediction_$prediction', records);
      await tester.pumpWidget(const SizedBox.shrink());
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
