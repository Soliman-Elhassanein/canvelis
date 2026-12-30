import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:canvelis/canvas/adapters/failure_log.dart';
import 'package:canvelis/canvas/adapters/performance_history.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/feedback/feedback_client.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/live_performance.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/failure_log.dart';

FrameTiming timing(int number, int start) => FrameTiming(
  frameNumber: number,
  vsyncStart: start,
  buildStart: start + 100,
  buildFinish: start + 2000,
  rasterStart: start + 3000,
  rasterFinish: start + 6000,
  rasterFinishWallTime: start + 6000,
);

String fullReport() => benchmarkReport({
  for (final workload in Workload.values) workload: workloadSamples(workload, 62),
});

InkSummary workloadSamples(Workload workload, int count) {
  final meter = InkMeter();
  for (var i = 1; i <= count; i++) {
    final picture = Object();
    meter
      ..input(workload.device, i * 10000, 100)
      ..submitted(picture)
      ..painted(picture, i, drawUs: 1000)
      ..timings([timing(i, i * 10000)]);
  }
  return meter.summary(60, InkRenderer.velloPreview);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('collection and overlay are independently opt-in and metric choices survive reload', () {
    const initial = DeviceSettings();
    expect(initial.performance.collect, isFalse);
    expect(initial.performance.overlay, isFalse);
    final saved = initial.copyWith(performance: const PerformanceOptions(
      collect: true, metrics: {PerformanceMetric.latency},
    ));
    final restored = DeviceSettings.fromJson(saved.toJson()).performance;
    expect(restored.collect, isTrue);
    expect(restored.overlay, isFalse);
    expect(restored.metrics, {PerformanceMetric.latency});
    expect(restored.copyWith(overlay: true, collect: false).collect, isFalse);
  });

  test('coalesced arrivals wait for the first painted frame and match only its timing', () {
    final meter = InkMeter();
    final first = Object();
    final second = Object();
    meter
      ..input(InputDevice.pen, 1000, 80)
      ..submitted(first)
      ..input(InputDevice.pen, 3000, 120)
      ..submitted(second)
      ..painted(first, 12, drawUs: 1300)
      ..painted(first, 13)
      ..painted(second, 14, drawUs: 700)
      ..timings([timing(13, 20000), timing(14, 30000), timing(12, 10000), timing(12, 10000)]);
    final report = meter.summary(100, InkRenderer.flutter);
    expect(report.samples, 2);
    expect(report.median, 15);
    expect(report.p95, 33);
    expect(report.worst, 33);
    expect(report.processing, .1);
    expect(report.raster, 3);
    expect(report.draw, 1);
    expect(report.fps, 50);
    expect(report.engineFps, 100);
    expect(report.dropped, 1);
    expect(report.queue, 1);
  });

  test('active intervals exclude pauses, new strokes and event-free repaints', () {
    final meter = InkMeter();
    final picture = Object();
    void ink(int number, int arrival, int vsync) {
      meter
        ..input(InputDevice.pen, arrival, 100)
        ..submitted(picture)
        ..painted(picture, number, drawUs: 1000)
        ..timings([timing(number, vsync)]);
    }

    ink(1, 1000, 10000);
    meter..painted(picture, 2, drawUs: 50000)..timings([timing(2, 20000), timing(3, 30000)]);
    ink(4, 11000, 40000);
    ink(5, 1000000, 1010000);
    meter.beginStroke();
    ink(6, 1011000, 1020000);
    ink(7, 1021000, 1030000);
    final report = meter.summary(100, InkRenderer.flutter, reset: true);
    expect(report.fps, 50);
    expect(report.engineFps, 100);
    expect(report.intervals, 2);
    expect(report.activeFrames, 5);
    expect(report.dropped, 2);
    expect(report.draw, 1);
    ink(8, 1031000, 1040000);
    expect(meter.summary(100, InkRenderer.flutter, reset: true).fps, 100);
    meter..painted(picture, 9)..timings([timing(9, 1050000)]);
    final idle = meter.summary(100, InkRenderer.flutter);
    expect(idle.fps, isNull);
    expect(idle.dropped, isNull);
    expect(idle.raster, isNull);
  });

  test('draw, rate and input wait belong to the picture actually painted', () {
    final first = Object();
    final meter = InkMeter()
      ..input(InputDevice.mouse, 1000, 100, started: 3000)
      ..submitted(first, drawUs: 500, refresh: 120, renderer: InkRenderer.cpuReadback)
      ..input(InputDevice.mouse, 4000, 100)
      ..submitted(Object(), drawUs: 9000, refresh: 60, renderer: InkRenderer.gpuDirect)
      ..painted(first, 1)
      ..timings([timing(1, 10000)]);
    final report = meter.summary(60, InkRenderer.gpuDirect);
    expect(report.draw, .5);
    expect(report.renderer, InkRenderer.cpuReadback);
    expect(report.hz, 120);
    expect(report.inputWait, 2);
    expect(report.median, 15);
    expect(report.dropped, isNull);
  });

  test('impossible processing and mixed refresh cannot produce a slot estimate', () {
    final meter = InkMeter();
    for (var i = 1; i <= 3; i++) {
      final picture = Object();
      meter
        ..input(InputDevice.pen, i * 10000, i == 3 ? 3000 : 10)
        ..submitted(picture, refresh: i == 1 ? 60 : 120)
        ..painted(picture, i)
        ..timings([timing(i, i * 10000)]);
    }
    final report = meter.summary(120, InkRenderer.flutter);
    expect(report.samples, 2);
    expect(report.hz, isNull);
    expect(report.dropped, isNull);
  });

  testWidgets('a silent canvas expires the last overlay reading', (tester) async {
    final monitor = LivePerformance(false)..show(true);
    try {
      final picture = Object();
      monitor.meter..input(InputDevice.pen, 1000, 10)..submitted(picture)..painted(picture, 1);
      tester.platformDispatcher.onReportTimings!([timing(1, 10000)]);
      await tester.pump(const Duration(milliseconds: 250));
      expect(monitor.display.value?.samples, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(monitor.display.value, isNull);
    } finally {
      monitor.dispose();
    }
  });

  test('a missing paint timing cannot manufacture a long active interval', () {
    final meter = InkMeter();
    final picture = Object();
    for (var i = 1; i <= 3; i++) {
      meter
        ..input(InputDevice.pen, i * 1000, 10)
        ..submitted(picture)
        ..painted(picture, i);
    }
    meter.timings([timing(1, 10000), timing(3, 40000)]);
    final report = meter.summary(100, InkRenderer.flutter);
    expect(report.samples, 2);
    expect(report.fps, isNull);
    expect(report.dropped, isNull);
  });

  test('legacy reports remain readable without accepting arbitrary metric names', () {
    const live = [
      'Live 2026-01-01T00:00:00.000Z',
      'mouse · 2 samples',
      'Input to raster finish (ms) · median 1.0 · P95 2.0 · worst 2.0',
      'Mean (ms) · processing 0.1 · draw 0.2 · queue 0.3 · raster 0.4',
      'FPS 60.0 · estimated drops 0 · 60.0 Hz · flutter',
    ];
    expect(validLive(live, 0), isTrue);
    final report = fullReport();
    expect(completeBenchmark(report), isTrue);
    expect(completeBenchmark(report.replaceFirst('Flutter FPS', 'private.canvas')), isFalse);
    expect(completeBenchmark(report.replaceFirst('62 ink frames', '61 ink frames')), isFalse);
    expect(completeBenchmark(report.replaceFirst('61 active intervals', '60 active intervals')), isFalse);
  });

  test('continuous preview includes delayed injection and skips no engine gaps', () {
    final meter = InkMeter();
    final picture = Object();
    meter
      ..input(InputDevice.mouse, 1000, 100)
      ..submitted(picture)
      ..painted(picture, 1)
      ..input(InputDevice.mouse, 39000, 100)
      ..submitted(picture)
      ..painted(picture, 2)
      ..timings([timing(1, 10000), timing(2, 40000)]);
    final preview = meter.summary(100, InkRenderer.velloPreview);
    expect(preview.fps, closeTo(100 / 3, .001));
    expect(preview.engineFps, preview.fps);
    expect(preview.dropped, 2);
    expect(meter.summary(100, InkRenderer.flutter).fps, isNull);
  });

  test('superseded submissions join the newer picture once and absent timing stays unavailable', () {
    final meter = InkMeter();
    final picture = Object();
    meter
      ..input(InputDevice.mouse, 1000, 80)
      ..submitted(Object())
      ..input(InputDevice.mouse, 2000, 100)
      ..submitted(picture)
      ..painted(picture, 7)
      ..timings([timing(6, 10000)]);
    expect(meter.summary(0, InkRenderer.flutter).median, isNull);
    meter.timings([timing(7, 10000)]);
    final report = meter.summary(0, InkRenderer.flutter);
    expect(report.samples, 2);
    expect(report.median, 14);
    expect(report.worst, 15);
    expect(report.dropped, isNull);
  });

  test('cancelling unpainted ink does not count it against a later frame', () {
    final picture = Object();
    final meter = InkMeter()
      ..input(InputDevice.mouse, 1000, 80)
      ..beginStroke()
      ..input(InputDevice.touch, 1500, 40)
      ..cancelStroke()
      ..submitted(picture)
      ..painted(picture, 10)
      ..timings([timing(10, 20000)]);
    final summary = meter.summary(120, InkRenderer.cpuReadback);
    expect(summary.samples, 1);
    expect(summary.devices, {InputDevice.mouse});
  });

  testWidgets('display refresh is throttled, stops when hidden and unregisters on disposal', (tester) async {
    final monitor = LivePerformance(false)..show(true);
    final picture = Object();
    void send(int frame) {
      monitor.meter
        ..input(InputDevice.mouse, 1000, 80)
        ..submitted(picture)
        ..painted(picture, frame);
      tester.platformDispatcher.onReportTimings!([timing(frame, 30000)]);
    }
    send(1);
    await tester.pump(const Duration(milliseconds: 249));
    expect(monitor.display.value, isNull);
    await tester.pump(const Duration(milliseconds: 1));
    final shown = monitor.display.value;
    expect(shown?.median, 35);
    monitor.show(false);
    send(2);
    await tester.pump(const Duration(milliseconds: 500));
    expect(monitor.display.value, same(shown));
    monitor.dispose();
    monitor.meter.summary(60, InkRenderer.flutter, reset: true);
    monitor.meter.painted(picture, 3);
    tester.platformDispatcher.onReportTimings?.call([timing(3, 40000)]);
    expect(monitor.meter.measured, isFalse);
  });

  test('closing the canvas accepts only timings already awaiting raster completion', () async {
    final folder = Directory.systemTemp.createTempSync('late-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final monitor = LivePerformance(true);
    final picture = Object();
    monitor.meter
      ..input(InputDevice.pen, 1000, 75)
      ..submitted(picture)
      ..painted(picture, 4);
    monitor.dispose(drain: true);
    binding.platformDispatcher.onReportTimings!([timing(5, 80000), timing(4, 10000)]);
    final preview = await previewFailureLog();
    expect(preview, contains('median 15.0'));
    expect(preview, isNot(contains('85.0')));
  });

  test('slowdown is readable without a crash and retained with a subsequent failure', () async {
    final folder = Directory.systemTemp.createTempSync('history-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final picture = Object();
    final meter = InkMeter()
      ..input(InputDevice.pen, 1000, 100)
      ..submitted(picture)
      ..painted(picture, 7)
      ..timings([timing(7, 100000)]);
    logPerformance(meter.summary(60, InkRenderer.flutter));
    final live = await previewFailureLog();
    expect(live, contains('Live'));
    expect(live, contains('105'));
    logFailure('Saving failed', FileSystemException('secret', '/synthetic/private-note'));
    await failuresWritten();
    startTestLog(folder.path);
    final preview = await previewFailureLog();
    expect(preview.split('\n\n').where((entry) => entry.contains('Saving failed')).single, contains('105'));
    expect(preview, isNot(contains('private')));
    expect(preview, isNot(contains('secret')));
  });

  test('timings and arrivals are bounded when the platform withholds callbacks', () {
    final meter = InkMeter();
    final picture = Object();
    for (var i = 0; i < 5000; i++) {
      meter.input(InputDevice.touch, i, 30);
    }
    meter..submitted(picture)..painted(picture, 1)..timings([timing(1, 10000)]);
    final report = meter.summary(60, InkRenderer.mixed, reset: true);
    expect(report.samples, 2048);
    expect(report.worst, 13.048);
    expect(meter.measured, isFalse);
    for (var i = 2; i < 500; i++) {
      meter
        ..input(InputDevice.touch, i, 30)
        ..submitted(picture)
        ..painted(picture, i);
    }
    meter.timings([timing(2, 12000)]);
    expect(meter.measured, isFalse);
  });

  test('a complete benchmark survives storage, preview and an offline draft unchanged', () async {
    final folder = Directory.systemTemp.createTempSync('benchmark-roundtrip-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final client = FeedbackClient();
    expect(client.draftScope.$2, isNull);
    final report = fullReport();
    const line = 'mouse · 62 samples';
    expect(report, contains(line));
    expect(await storeBenchmark(report), isTrue);
    expect(await lastBenchmark(), report);
    final preview = await client.previewLog();
    expect(preview, '$report\n\n');
    expect(hasLegacyFailures(preview), isFalse);
    FeedbackDraft draft(String log) => FeedbackDraft(message: 'Synthetic', type: FeedbackType.bug, log: log);
    expect(await client.submit(draft(preview)), FeedbackResult.saved);
    expect((await FeedbackClient().loadDraft())?.log, preview);
    for (final replacement in ['mouse 62 samples', 'pen · 62 samples', 'mouse · 61 samples', '$line extra']) {
      final invalid = report.replaceFirst(line, replacement);
      expect(await storeBenchmark(invalid), isFalse);
      expect(hasLegacyFailures('$invalid\n\n'), isTrue);
      await expectLater(client.submit(draft('$invalid\n\n')), throwsFormatException);
      expect(await lastBenchmark(), report);
      expect(await client.previewLog(), preview);
    }
  });

  test('benchmark survives rotation, rejects extra fields and fits the same preview budget', () async {
    final folder = Directory.systemTemp.createTempSync('benchmark-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final report = fullReport();
    expect(await storeBenchmark(report), isTrue);
    expect(await lastBenchmark(), report);
    expect(await storeBenchmark(report.replaceFirst('velloPreview', 'unknown')), isFalse);
    final log = File('${folder.path}/failures.log');
    await log.writeAsString('old\n${'x' * (failureLogLimit - 6)}\n\n');
    logPerformance(InkMeter().summary(60, InkRenderer.cpuReadback));
    final preview = await previewFailureLog();
    expect(utf8.encode(preview).length, lessThanOrEqualTo(failureLogLimit));
    expect(await log.length(), lessThanOrEqualTo(failureLogLimit));
    expect(preview, contains(report));
    expect(preview, contains('Live '));
    expect(hasLegacyFailures(preview), isFalse);
    expect(hasLegacyFailures(preview.replaceFirst('cpuReadback', 'private.canvas')), isTrue);
    await File('${folder.path}/benchmark.log').writeAsString('$report\nprivate.canvas');
    expect(await lastBenchmark(), isNull);
    expect(await previewFailureLog(), isNot(contains('private.canvas')));
  });

  test('a blocked log path does not poison subsequent writes', () async {
    final folder = Directory.systemTemp.createTempSync('blocked-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final block = Directory('${folder.path}/failures.log')..createSync();
    final summary = InkMeter().summary(60, InkRenderer.unavailable);
    logPerformance(summary);
    expect(await previewFailureLog(), isEmpty);
    block.deleteSync();
    logPerformance(summary);
    expect(await previewFailureLog(), contains('Live '));
  });

  test('a malformed diagnostic is excluded from preview and a restored draft', () async {
    final folder = Directory.systemTemp.createTempSync('validation-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    const date = '2026-01-01T00:00:00.000Z';
    const header = '$date development linux [redacted-v2]';
    const allowed = '$header\nUncaught error: StateError\n\n';
    final live = 'Live $date\n${InkMeter().summary(60, InkRenderer.flutter).description}';
    final bad = [
      '$header\nPerformance live {"renderer":"unknown"}',
      '$header\nunknown\n$live',
      '$header\nUncaught error: StateError\nunknown\n$live',
      '$header\nUncaught error: UnknownError',
      '$header\n$live\nunknown',
      '${header.replaceFirst("linux", "unknown")}\nUncaught error',
      fullReport().replaceFirst('development', '1.2+unknown.file'),
    ];
    for (final entry in bad) {
      expect(hasLegacyFailures('$allowed$entry\n\n'), isTrue);
    }
    final contents = '$allowed${bad.join("\n\n")}\n\n';
    await File('${folder.path}/failures.log').writeAsString(contents);
    expect(await previewFailureLog(), allowed);
    await File('${folder.path}/feedback-draft.json').writeAsString(jsonEncode({
      'version': 2, 'draft': {'type': 'bug', 'message': 'Keep', 'images': [], 'log': contents},
    }));
    final restored = await FeedbackClient().loadDraft();
    expect(restored?.message, 'Keep');
    expect(restored?.log, isNull);
  });

  test('a replacement without input or retained ink cannot acquire an older event', () {
    final original = Object();
    final replacement = Object();
    final meter = InkMeter()
      ..input(InputDevice.mouse, 1000, 100)
      ..submitted(original)
      ..submitted(replacement)
      ..painted(replacement, 10)
      ..timings([timing(10, 3000)]);
    expect(meter.summary(60, InkRenderer.flutter).samples, 0);
  });

  test('a replacement retaining the original ink still resolves its arrival', () {
    final replacement = Object();
    final meter = InkMeter()
      ..input(InputDevice.mouse, 1000, 100)
      ..submitted(Object())
      ..submitted(replacement, containsInk: true)
      ..painted(replacement, 10)
      ..timings([timing(10, 3000)]);
    expect(meter.summary(60, InkRenderer.flutter).median, 8);
  });

  test('history invalidation retires only events that never reached paint', () {
    final shown = Object();
    final undone = Object();
    final later = Object();
    final meter = InkMeter()
      ..input(InputDevice.pen, 1000, 100)
      ..submitted(shown)
      ..painted(shown, 1)
      ..input(InputDevice.pen, 2000, 100)
      ..submitted(undone)
      ..discardUnpainted()
      ..submitted(later)
      ..painted(later, 2)
      ..timings([timing(2, 20000), timing(1, 10000)]);
    expect(meter.summary(60, InkRenderer.flutter).samples, 1);
    expect(meter.summary(60, InkRenderer.flutter).worst, 15);
  });

  group('visible collection', () {
    setUp(() {
      final folder = Directory.systemTemp.createTempSync('window-');
      addTearDown(() => folder.deleteSync(recursive: true));
      startTestLog(folder.path);
    });

    for (final (scenario, visibleFrom, reopen, samples) in [
      ('both hidden', 3, false, 0),
      ('hidden then visible', 2, false, 1),
      ('both visible', 1, false, 2),
      ('previous visible session', 1, true, 0),
    ]) {
      testWidgets('late paint timings with $scenario only display current samples', (tester) async {
        final monitor = LivePerformance(true);
        try {
          final picture = Object();
          for (var frame = 1; frame <= 2; frame++) {
            if (frame == visibleFrom) monitor.show(true);
            monitor.meter
              ..input(InputDevice.pen, frame * 16667, 10)
              ..submitted(picture, refresh: 60)
              ..painted(picture, frame);
          }
          if (reopen) monitor.show(false);
          monitor.show(true);
          tester.platformDispatcher.onReportTimings!([timing(1, 16667), timing(2, 33334)]);
          await tester.pump(const Duration(milliseconds: 250));
          final shown = monitor.display.value;
          if (samples == 0) {
            expect(shown, isNull);
          } else {
            expect(shown?.samples, samples);
            expect(shown?.intervals, samples - 1);
            expect(shown?.fps, samples == 2 ? closeTo(60, .01) : isNull);
            expect(shown?.engineFps, samples == 2 ? closeTo(60, .01) : isNull);
          }
          final history = monitor.meter.summary(60, InkRenderer.flutter);
          expect(history.samples, 2);
          expect(history.fps, closeTo(60, .01));
        } finally {
          await tester.runAsync(() async {
            monitor.dispose();
            await pendingFailureWrites;
          });
        }
      });
    }

    testWidgets('reopening after a minute of hidden collection starts with no stale reading', (tester) async {
      final monitor = LivePerformance(true)..show(true);
      try {
        final picture = Object();
        monitor.meter..input(InputDevice.pen, 1000, 10)..submitted(picture)..painted(picture, 1);
        tester.platformDispatcher.onReportTimings!([timing(1, 10000)]);
        await tester.pump(const Duration(milliseconds: 250));
        final shown = monitor.display.value;
        expect(shown?.samples, 1);
        monitor.show(true);
        expect(monitor.display.value, same(shown));
        monitor.show(false);
        await tester.runAsync(() async {
          monitor.flush();
          await pendingFailureWrites;
        });
        await tester.pump(const Duration(minutes: 1));
        monitor.show(true);
        expect(monitor.display.value, isNull);
        monitor.meter..input(InputDevice.pen, 60001000, 10)..submitted(picture)..painted(picture, 2);
        tester.platformDispatcher.onReportTimings!([timing(2, 60003000)]);
        await tester.pump(const Duration(milliseconds: 250));
        expect(monitor.display.value?.median, 8);
        expect(monitor.meter.summary(60, InkRenderer.flutter).samples, 1);
      } finally {
        await tester.runAsync(() async {
          monitor.dispose();
          await pendingFailureWrites;
        });
      }
    });

    testWidgets('display windows are independent of collection and manual flushing', (tester) async {
      final monitor = LivePerformance(true)..show(true);
      void arrive(int number, int start) {
        final picture = Object();
        monitor.meter
          ..input(InputDevice.pen, 1000, 100)
          ..submitted(picture)
          ..painted(picture, number);
        tester.platformDispatcher.onReportTimings!([timing(number, start)]);
      }
      arrive(1, 3000);
      await tester.runAsync(() async {
        monitor.flush();
        await pendingFailureWrites;
      });
      await tester.pump(const Duration(milliseconds: 250));
      expect(monitor.display.value?.median, 8);
      arrive(2, 5000);
      await tester.pump(const Duration(milliseconds: 250));
      arrive(3, 10000);
      await tester.pump(const Duration(milliseconds: 250));
      expect(monitor.display.value?.median, 15);
      expect(monitor.meter.summary(60, InkRenderer.flutter).samples, 2);
      await tester.runAsync(() async {
        monitor.dispose();
        await pendingFailureWrites;
      });
    });
  });

  test('ordinary shutdown persists the final interval before disposal', () async {
    final folder = Directory.systemTemp.createTempSync('shutdown-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final monitor = LivePerformance(true);
    addTearDown(monitor.dispose);
    final picture = Object();
    monitor.meter
      ..input(InputDevice.pen, 1000, 100)
      ..submitted(picture)
      ..painted(picture, 1);
    binding.platformDispatcher.onReportTimings!([timing(1, 3000)]);
    await failuresWritten();
    expect(File('${folder.path}/failures.log').readAsStringSync(), contains('median 8.0'));
  });

  test('partial coverage cannot replace a complete benchmark', () async {
    final folder = Directory.systemTemp.createTempSync('coverage-');
    addTearDown(() => folder.deleteSync(recursive: true));
    startTestLog(folder.path);
    final complete = fullReport();
    expect(await storeBenchmark(complete), isTrue);
    for (final count in [1, 61]) {
      final partial = benchmarkReport({
        for (final workload in Workload.values) workload: workloadSamples(workload, workload.index == 0 ? count : 62),
      });
      expect(await storeBenchmark(partial), isFalse);
      expect(await lastBenchmark(), complete);
    }
    final empty = benchmarkReport({
      for (final workload in Workload.values) workload: workloadSamples(workload, 0),
    });
    expect(await storeBenchmark(empty), isFalse);
    expect(await lastBenchmark(), complete);
  });

  test('empty saved selection still shows a reading when the shortcut turns on', () {
    final options = PerformanceOptions.fromJson({'metrics': []});
    expect(options.copyWith(overlay: true).metrics, isNotEmpty);
  });
}
