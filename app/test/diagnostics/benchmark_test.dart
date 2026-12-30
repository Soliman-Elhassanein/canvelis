import 'dart:io';

import 'package:canvelis/canvas/adapters/failure_log.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:canvelis/canvas/adapters/performance_history.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/screens/ink_benchmark.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('simulated workloads leave the open document alone and results reopen at each size', (tester) async {
    final folder = Directory.systemTemp.createTempSync('ink-benchmark-');
    platform.useAppDirectories(data: folder.path, cache: null);
    addTearDown(() {
      platform.useAppDirectories(data: null, cache: null);
      folder.deleteSync(recursive: true);
      tester.view.reset();
    });
    core.loadScene(seed: BigInt.from(42), strokes: 12);
    final before = core.debugSessionStats().strokeCount;
    final undo = core.canUndo();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 720);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(body: Builder(builder: (context) => Column(children: [
        for (final run in [true, false])
          TextButton(onPressed: () => showBenchmark(context, run: run), child: Text(run ? 'Run' : 'View')),
      ]))),
    ));
    expect(folder.listSync(), isEmpty);
    final previous = benchmarkReport({
      for (final workload in Workload.values) workload: InkSummary(
        devices: {workload.device}, samples: 62, activeFrames: 62, intervals: 61, engineFps: 60, median: 10, p95: 12, worst: 15,
        processing: 1, draw: 2, queue: 1, raster: 3, fps: 60, dropped: 0, hz: 60, renderer: InkRenderer.velloPreview,
      ),
    });
    expect(await tester.runAsync(() => storeBenchmark(previous)), isTrue);
    await tester.tap(find.text('Run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    for (var i = 0; i < 650 && find.text('Ink benchmark').evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    await pumpUntilFound(tester, find.text('Benchmark results'));
    expect(core.debugSessionStats().strokeCount, before);
    expect(core.canUndo(), undo);
    final saved = await tester.runAsync(lastBenchmark);
    expect(saved, previous);
    expect(find.textContaining('Incomplete'), findsOneWidget);
    for (final width in [375.0, 820.0, 1280.0]) {
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = Size(width, 720);
      await tester.pump();
      await tester.tap(find.text('View'));
      await pumpUntilFound(tester, find.text('Benchmark results'));
      for (final workload in Workload.values) {
        expect(find.text(workload.label), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    }
  });
}
