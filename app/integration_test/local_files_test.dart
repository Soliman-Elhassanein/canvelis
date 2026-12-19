import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

double percentile(List<int> values, double fraction) {
  if (values.isEmpty) return 0;
  final sorted = values..sort();
  return sorted[((sorted.length - 1) * fraction).round()].toDouble();
}

/// Our synchronous work per frame, the part a background save could slow down.
List<int> frameWork(RunRecords records) => records.lines
  .where((line) => line['kind'] == 'frame')
  .map<int>((frame) =>
    (frame['input_us'] as int) + (frame['core_us'] as int) + (frame['draw_us'] as int))
  .where((total) => total > 0)
  .toList();

/// The stated latency metric: our processing from the frame cutoff to the frame's
/// handoff, from the FrameTimings the run records matched.
Map<String, List<int>> cutoffToHandoff(RunRecords records) {
  final timings = <Object?, int>{};
  for (final line in records.lines) {
    final elapsed = line['cutoff_to_handoff_us'];
    if (line['kind'] == 'frame' && elapsed is int) timings[line['frame_id']] = elapsed;
  }
  final framesByGesture = <String, Set<Object?>>{};
  for (final line in records.lines) {
    final gesture = line['gesture'];
    final frame = line['frame_id'];
    if (line['kind'] == 'input' && gesture is String && timings.containsKey(frame)) {
      framesByGesture.putIfAbsent(gesture, () => {}).add(frame);
    }
  }
  return framesByGesture.map((gesture, frames) =>
    MapEntry(gesture, frames.map((frame) => timings[frame]!).toList()));
}

int deliveredInputs(RunRecords records) => records.lines
  .where((line) => line['kind'] == 'frame')
  .fold(0, (total, frame) => total + (frame['samples'] as int));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvas-local-');
    addTearDown(() => root.delete(recursive: true));
  });

  test('a hundred thousand stroke canvas saves and reopens in time', () async {
    core.loadScene(seed: BigInt.from(42), strokes: 100_000);
    final store = LocalStore(directory: root.path);
    final id = LocalStore.newCanvasId();
    final saving = Stopwatch()..start();
    final bytes = await core.saveDocument(canvasId: id);
    await store.write(bytes);
    saving.stop();

    core.loadScene(seed: BigInt.zero, strokes: 0);
    final reopening = Stopwatch()..start();
    await core.openDocument(bytes: (await store.read())!);
    core.invalidateTiles();
    final frame = core.frame(width: 1280, height: 720, frameIntervalUs: BigInt.from(8_333));
    reopening.stop();
    debugPrint('local files: ${bytes.length} bytes, save ${saving.elapsedMilliseconds} ms, '
      'reopen ${reopening.elapsedMilliseconds} ms');
    expect(frame.tiles, isNotEmpty);
    expect(reopening.elapsed, lessThan(const Duration(seconds: 2)),
      reason: 'a 100,000-stroke canvas must reopen to its first frame in under 2 s');
  });

  Future<Rect> pumpScreen(WidgetTester tester, RunRecords records) async {
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      key: ValueKey(records), inkLayer: false, records: records)));
    await tester.pump();
    final canvas = tester.getRect(find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter is CanvasPainter));
    return Rect.fromLTRB(canvas.left + 80, canvas.top + 160, canvas.right - 40, canvas.bottom - 40);
  }

  Future<void> replay(WidgetTester tester, Rect area) async {
    for (var index = 0; index < 6; index++) {
      final y = area.top + area.height * (index + 1) / 7;
      final gesture = await tester.startGesture(Offset(area.left, y),
        kind: PointerDeviceKind.stylus);
      for (var step = 1; step <= 12; step++) {
        await gesture.moveTo(Offset(area.left + area.width * step / 12,
          y + 4 * math.sin(step.toDouble())));
        await tester.pump();
      }
      await gesture.up();
      await tester.pump();
    }
    final pan = await tester.startGesture(area.center,
      kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    for (var step = 0; step < 24; step++) {
      await pan.moveBy(Offset(area.width / 200, -area.height / 300));
      await tester.pump();
    }
    await pan.up();
    await tester.pump();
    for (var step = 0; step < 24; step++) {
      tester.binding.handlePointerEventForSource(PointerScrollEvent(
        position: area.center, scrollDelta: Offset(0, step % 2 == 0 ? -53.0 : 53.0),
        kind: PointerDeviceKind.mouse), source: TestBindingEventSource.test);
      await tester.pump();
    }
    await tester.pump();
  }

  testWidgets('draw, pan and zoom keep working while saves run', (tester) async {
    core.loadScene(seed: BigInt.from(42), strokes: 100_000);
    final store = LocalStore(directory: root.path);
    final id = LocalStore.newCanvasId();

    final plain = RunRecords();
    final area = await pumpScreen(tester, plain);
    await replay(tester, area);
    await plain.drainTimings(pump: tester.pump);
    final quietWork = frameWork(plain);
    final quietHandoff = cutoffToHandoff(plain);
    final quiet = deliveredInputs(plain);
    expect(quiet, greaterThan(0));
    expect(quietWork, isNotEmpty);

    final saving = RunRecords();
    core.loadScene(seed: BigInt.from(42), strokes: 100_000);
    await pumpScreen(tester, saving);
    var writes = 0;
    // Autosave fires at most once a second; the replay runs with saves at that cadence.
    final background = () async {
      for (var index = 0; index < 6; index++) {
        await store.write(await core.saveDocument(canvasId: id));
        writes++;
        await Future<void>.delayed(const Duration(milliseconds: 900));
      }
    }();
    await replay(tester, area);
    await background;
    await tester.pumpWidget(const SizedBox.shrink());
    await saving.drainTimings(pump: tester.pump);

    final busyWork = frameWork(saving);
    final busyHandoff = cutoffToHandoff(saving);
    debugPrint('local files: per-frame processing work (input+core+draw) p95/p99, quiet '
      '${percentile(quietWork, 0.95).toStringAsFixed(0)}/${percentile(quietWork, 0.99).toStringAsFixed(0)} us, '
      'during saves ${percentile(busyWork, 0.95).toStringAsFixed(0)}/'
      '${percentile(busyWork, 0.99).toStringAsFixed(0)} us, '
      '${deliveredInputs(saving)} inputs while $writes saves ran');
    expect(writes, 6);
    expect(deliveredInputs(saving), quiet,
      reason: 'no input is lost while saves are in progress');
    for (final gesture in ['draw', 'pan', 'zoom']) {
      final quiet = quietHandoff[gesture] ?? [];
      final busy = busyHandoff[gesture] ?? [];
      expect(quiet, isNotEmpty, reason: '$gesture needs a measured baseline');
      expect(busy, isNotEmpty, reason: '$gesture needs a measurement during saves');
      debugPrint('local files: $gesture cutoff-to-handoff p95/p99 (us), '
        'quiet ${percentile(quiet, 0.95)}/${percentile(quiet, 0.99)} (${quiet.length} frames), '
        'during saves ${percentile(busy, 0.95)}/${percentile(busy, 0.99)} (${busy.length} frames)');
      expect(percentile(busy, 0.95), lessThanOrEqualTo(percentile(quiet, 0.95) * 1.2),
        reason: '$gesture cutoff-to-handoff p95 stays within 20% of the quiet baseline');
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.linux}));
}
