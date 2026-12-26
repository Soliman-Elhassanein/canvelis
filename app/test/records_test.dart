import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/records.dart';

const common = <String, Object?>{'prediction': false, 'predictor': null};

FrameTiming timing(int vsync, {int buildStart = 100, int? end}) => FrameTiming(
  vsyncStart: vsync, buildStart: buildStart, buildFinish: buildStart + 30,
  rasterStart: buildStart + 50, rasterFinish: end ?? buildStart + 80,
  rasterFinishWallTime: 1000,
);

void main() {
  int frame(RunRecords records, int vsync, {int cutoffUs = 100,
      Map<int, String> inputs = const {}}) =>
    records.frame(common: common, vsyncUs: vsync, cutoffUs: cutoffUs,
      inputs: inputs, inputUs: 3, coreUs: 5, drawUs: 7, memoryBytes: 1024, pictureBytes: 512);

  test('a release build keeps no records unless a run passes its own', () {
    expect(RunRecords.unlessRelease(release: true), isNull);
    expect(RunRecords.unlessRelease(release: false), isNotNull);
  });

  test('bounded sessions keep chronological rows and exact recent frame links', () {
    final records = RunRecords(maxLines: 8);
    for (var id = 0; id < 10000; id++) {
      final cutoff = 100 + id * 100;
      records.input(common: common, id: id, inputType: 'pen',
        phase: id.isEven ? 'down' : 'up', pointer: id ~/ 2,
        arrivalUs: cutoff - 10, osEventUs: cutoff - 10);
      expect(frame(records, cutoff, cutoffUs: cutoff, inputs: {id: 'draw'}), id);
    }
    expect(records.lines, hasLength(8));
    expect(records.lines.map((row) => row['frame_id']),
      [9996, 9996, 9997, 9997, 9998, 9998, 9999, 9999]);
    expect(records.retainedCounts['pending_frames'], 4);
    expect(records.retainedCounts['live_pointers'], 0);
    records.timings([timing(1000000, buildStart: 1000000)]);
    expect(records.lines[6]['wait_us'], 10);
    expect(records.lines[6]['handoff_us'], 1000080);
    expect(records.lines.last['timing_status'], 'matched');
    expect(records.retainedCounts['pending_frames'], 3);
  });

  test('bounded captures release old web callbacks and keep a live stroke', () {
    final callbacks = <void Function(int)>[];
    final records = RunRecords(maxLines: 4, webHandoff: callbacks.add);
    void draw(int id, String phase, double x) {
      records.input(common: common, id: id, inputType: 'pen', pointer: 1,
        phase: phase, x: x, y: 0, arrivalUs: id * 10, osEventUs: id * 10);
      records.frame(common: common, vsyncUs: id * 10, cutoffUs: id * 10,
        inputs: {id: 'draw'}, inputUs: 0, coreUs: 0, drawUs: 0,
        memoryBytes: null, activeTip: [x + 1, 0]);
    }
    draw(0, 'down', 0);
    draw(1, 'move', 2);
    draw(2, 'move', 4);
    callbacks.first(5);
    callbacks.last(25);
    expect(records.lines.last['tip_lag_px'], 1);
    expect(records.lines.last['overshoot_px'], 1);
    expect(records.lines[2]['handoff_us'], 25);
    draw(3, 'cancel', 4);
    expect(records.retainedCounts['live_pointers'], 0);
  });

  test('evicting a pending frame does not make a shared timing exact', () {
    final records = RunRecords(maxLines: 1);
    frame(records, 100);
    frame(records, 110, cutoffUs: 110);
    records.timings([timing(100)]);
    expect(records.lines.single['timing_status'], 'ambiguous');
  });

  test('bounded native queues discard expired rows and match late samples', () {
    final records = RunRecords(maxLines: 4);
    Map<Object?, Object?> sample(int n) => {
      'time_us': n, 'phase': 'move', 'arrival_us': n - 1, 'commit_us': n + 1,
    };
    for (var n = 0; n < 100; n++) {
      records.nativeSamples([sample(n)]);
    }
    expect(records.retainedCounts['pending_native_timings'], 4);
    for (var n = 100; n < 200; n++) {
      records.input(common: {...common, 'ink_layer': 'metal'}, id: n,
        inputType: 'pen', phase: 'move', arrivalUs: n, osEventUs: n);
    }
    expect(records.retainedCounts['pending_inputs'], 4);
    expect(records.retainedCounts['pending_native_inputs'], 4);
    frame(records, 210, cutoffUs: 210, inputs: {199: 'draw'});
    records.nativeSamples([sample(199)]);
    expect(records.lines[2]['handoff_us'], 200);
    expect(records.lines[2]['wait_us'], 12);
    expect(records.retainedCounts['pending_native_inputs'], 2);
  });

  test('full capture keeps absolute list positions and late links', () {
    final records = RunRecords();
    for (var id = 0; id < 5000; id++) {
      frame(records, id * 100, cutoffUs: id * 100);
    }
    records.timings([timing(0, buildStart: 0)]);
    expect(records.lines, hasLength(5000));
    expect(records.lines.first['timing_status'], 'matched');
    expect(records.lines.last['frame_id'], 4999);
    expect(records.jsonLines(lineCount: 2).trim().split('\n'), hasLength(2));
  });

  test('tip lag uses the newest draw input at handoff from the same stroke', () {
    var now = 10;
    final callbacks = <void Function(int)>[];
    final records = RunRecords(clock: () => now, webHandoff: callbacks.add);
    void input(int id, String phase, double x, double y, {int pointer = 7}) {
      records.input(common: common, id: id, inputType: 'pen', pointer: pointer,
        phase: phase, x: x, y: y, arrivalUs: records.nowUs(), osEventUs: now);
    }
    input(0, 'down', 0, 0);
    now = 20;
    input(1, 'move', 3, 4);
    records.frame(common: common, vsyncUs: 20, cutoffUs: 20,
      inputs: {0: 'draw', 1: 'draw'}, inputUs: 0, coreUs: 0, drawUs: 0,
      memoryBytes: null, activeTip: [3, 4], activeLast: [3, 4]);
    now = 25;
    input(2, 'move', 6, 8);
    input(3, 'move', 99, 99, pointer: 8);
    now = 35;
    input(4, 'move', 30, 40);
    callbacks[0](30);
    final drawn = records.lines.firstWhere((line) => line['kind'] == 'frame');
    expect(drawn['tip_lag_px'], 5);
    expect(drawn['overshoot_px'], 0);
    records.frame(common: common, vsyncUs: 40, cutoffUs: 40, inputs: {},
      inputUs: 0, coreUs: 0, drawUs: 0, memoryBytes: null);
    callbacks[1](45);
    expect(records.lines.last['tip_lag_px'], isNull);
    expect(records.lines.last['overshoot_px'], isNull);
  });

  test('tip overshoot follows the stroke direction and never crosses an up', () {
    final callbacks = <void Function(int)>[];
    final records = RunRecords(webHandoff: callbacks.add);
    void input(int id, String phase, double x, double y) {
      records.input(common: common, id: id, inputType: 'pen', pointer: 4,
        phase: phase, x: x, y: y, arrivalUs: id * 10, osEventUs: id * 10);
    }
    input(0, 'down', 0, 0);
    input(1, 'move', 3, 4);
    records.frame(common: common, vsyncUs: 10, cutoffUs: 10,
      inputs: {0: 'draw', 1: 'draw'}, inputUs: 0, coreUs: 0, drawUs: 0,
      memoryBytes: null, activeTip: [6, 8], activeLast: [3, 4]);
    input(2, 'up', 3, 4);
    input(3, 'down', 90, 90);
    input(4, 'move', 99, 99);
    callbacks[0](50);
    final frame = records.lines.firstWhere((line) => line['kind'] == 'frame');
    expect(frame['tip_lag_px'], 5);
    expect(frame['overshoot_px'], 5);
  });

  test('native ink frames leave tip lag and overshoot unknown', () {
    late void Function(int) handoff;
    final records = RunRecords(webHandoff: (callback) => handoff = callback);
    records.input(common: common, id: 1, inputType: 'pen', phase: 'down',
      x: 1, y: 2, arrivalUs: 10, osEventUs: 10);
    records.frame(common: {...common, 'ink_layer': 'front_buffer'},
      vsyncUs: 10, cutoffUs: 10, inputs: {1: 'draw'},
      inputUs: 0, coreUs: 0, drawUs: 0, memoryBytes: null,
      activeTip: [1, 2], activeLast: [1, 2]);
    handoff(20);
    expect(records.lines.last['tip_lag_px'], isNull);
    expect(records.lines.last['overshoot_px'], isNull);
  });

  test('web inputs stop at their frame callback, using the injected clock', () {
    var now = 70;
    final callbacks = <void Function(int)>[];
    final records = RunRecords(clock: () => now, webHandoff: callbacks.add);
    for (var id = 0; id < 2; id++) {
      records.input(common: common, id: id, inputType: 'pen',
        arrivalUs: records.nowUs(), osEventUs: 30 + id);
      now += 30;
      frame(records, 90 + id * 100, cutoffUs: records.nowUs(),
        inputs: {id: 'draw'});
      now += 70;
    }
    records.input(common: common, id: 2, inputType: 'pen',
      arrivalUs: records.nowUs(), osEventUs: 32);
    final inputs = records.lines.where((row) => row['kind'] == 'input').toList();
    expect(inputs.map((row) => row['arrival_us']), [70, 170, 270]);
    expect(inputs.map((row) => row['handoff_us']), [null, null, null]);
    expect(callbacks, hasLength(2));
    records.timings([timing(90), timing(190, buildStart: 200)]);
    expect(inputs.map((row) => row['handoff_us']), [null, null, null]);
    callbacks[0](285);
    expect(inputs.map((row) => row['handoff_us']), [285, null, null]);
    callbacks[1](300);
    records.timings([timing(90)]);
    expect(inputs.map((row) => row['handoff_us']), [285, 300, null]);
    expect(inputs.take(2).map((row) => row['wait_us']), [30, 30]);
    expect(inputs.map((row) => row['os_event_us']), [30, 31, 32]);
    expect(inputs.map((row) => row['frame_id']), [0, 1, null]);
  });

  test('web FrameTiming fields stay null with web reasons before and after stop', () {
    late void Function(int) stop;
    final records = RunRecords(webHandoff: (callback) => stop = callback);
    frame(records, 90);
    for (var completed = 0; completed < 2; completed++) {
      if (completed == 1) stop(180);
      records.timings([timing(90)]);
      final row = jsonDecode(records.jsonLines()) as Map<String, dynamic>;
      for (final field in ['build_start_us', 'build_finish_us',
          'raster_start_us', 'raster_finish_us', 'build_us', 'shell_us',
          'queue_us', 'raster_us', 'total_us']) {
        expect(row[field], isNull, reason: field);
        expect(row['null_reason'][field], 'not reported on web', reason: field);
      }
    }
  });

  test('native inputs still stop at raster finish and preserve ink commits', () {
    final records = RunRecords(clock: () => 70);
    records.input(common: common, id: 1, inputType: 'pen',
      arrivalUs: records.nowUs(), osEventUs: 30);
    records.input(common: {...common, 'ink_layer': 'metal'}, id: 2,
      inputType: 'pen', arrivalUs: records.nowUs(), osEventUs: 31, commitUs: 95);
    frame(records, 90, inputs: {1: 'draw', 2: 'draw'});
    records.timings([timing(90)]);
    expect(records.lines[0]['handoff_us'], 180);
    expect(records.lines[1]['handoff_us'], 95);
    expect(records.lines.last['total_us'], 60);
  });

  test('export waits for a web stop without waiting for FrameTiming', () async {
    late void Function(int) stop;
    final records = RunRecords(webHandoff: (callback) => stop = callback);
    records.input(common: common, id: 1, inputType: 'pen',
      arrivalUs: 70, osEventUs: 30);
    frame(records, 90, inputs: {1: 'draw'});
    var pumps = 0;
    final path = (await records.export(pump: (_) async {
      pumps++;
      stop(185);
    }))!;
    final file = File(path);
    try {
      final rows = (await file.readAsLines()).map(jsonDecode).toList();
      expect(pumps, 1);
      expect(rows.first['handoff_us'], 185);
      expect(rows.last['build_us'], isNull);
      expect(rows.last['null_reason']['build_us'], 'not reported on web');
    } finally {
      await file.parent.delete(recursive: true);
    }
  });

  test('known timestamps split work and exclude queue from total', () {
    final records = RunRecords();
    frame(records, 90);
    records.timings([timing(90)]);
    final row = records.lines.single;
    expect(row['build_us'], 30);
    expect(row['shell_us'], 15);
    expect(row['queue_us'], 20);
    expect(row['raster_us'], 30);
    expect(row['total_us'], 60);
    expect(row['memory_bytes'], 1024);
    expect(row['picture_bytes'], 512);
  });

  test('delayed callbacks join by build interval despite next-frame vsync values', () {
    final records = RunRecords();
    for (var id = 0; id < 2; id++) {
      records.input(common: common, id: id, inputType: 'pen',
        arrivalUs: 70 + id * 100, osEventUs: 30 + id);
      frame(records, 190 + id * 100, cutoffUs: 100 + id * 100,
        inputs: {id: 'draw'});
    }
    records.timings([timing(190, buildStart: 200, end: 290),
      timing(12, buildStart: 400), timing(90)]);
    final inputs = records.lines.where((row) => row['kind'] == 'input').toList();
    expect(inputs.map((row) => row['frame_id']), [0, 1]);
    expect(inputs.map((row) => row['handoff_us']), [180, 290]);
    expect(inputs.map((row) => row['wait_us']), [30, 30]);
    expect(inputs.first['os_event_us'], 30);
    final frames = records.lines.where((row) => row['kind'] == 'frame').toList();
    expect(frames.map((row) => row['vsync_us']), [190, 290]);
    expect(frames.map((row) => row['build_start_us']), [100, 200]);
  });

  test('a timing shared by two cutoffs cannot score either frame', () {
    final records = RunRecords();
    frame(records, 90, cutoffUs: 105);
    frame(records, 90, cutoffUs: 110);
    records.timings([timing(90)]);
    expect(records.lines.map((row) => row['timing_status']), [
      'ambiguous', 'ambiguous',
    ]);
    expect(records.lines.map((row) => row['cutoff_to_handoff_us']), [
      null, null,
    ]);
  });

  test('cutoffs at either build boundary match independently of vsync', () {
    for (final cutoff in [100, 115, 130]) {
      final records = RunRecords();
      frame(records, 999, cutoffUs: cutoff);
      records.timings([timing(90)]);
      expect(records.lines.single['total_us'], 60);
    }
  });

  test('a matching vsync without a containing build keeps timing fields null', () {
    final records = RunRecords();
    records.input(common: common, id: 1, inputType: 'pen',
      arrivalUs: 70, osEventUs: 30);
    frame(records, 90, cutoffUs: 99, inputs: {1: 'draw'});
    records.timings([timing(90), timing(190, buildStart: 200)]);
    final rows = records.jsonLines().trim().split('\n').map(jsonDecode).toList();
    expect(rows.first['handoff_us'], isNull);
    expect(rows.first['null_reason']['handoff_us'], 'no FrameTiming contains the cutoff');
    expect(rows.last['build_us'], isNull);
    expect(rows.last['raster_us'], isNull);
    expect(rows.last['null_reason']['build_us'], 'no FrameTiming contains the cutoff');
  });

  test('empty frames survive and missing measurements have reasons', () {
    final records = RunRecords();
    frame(records, 90);
    final row = jsonDecode(records.jsonLines()) as Map<String, dynamic>;
    expect(row['samples'], 0);
    expect(row['build_us'], isNull);
    expect(row['total_us'], isNull);
    expect(row['gpu_us'], isNull);
    expect(row['null_reason']['build_us'], 'no FrameTiming contains the cutoff');
    expect(row['null_reason']['gpu_us'], 'not reported');
    records.timings([timing(90)]);
    final completed = jsonDecode(records.jsonLines()) as Map<String, dynamic>;
    expect(completed['null_reason'].containsKey('build_us'), isFalse);
  });

  test('unrendered input stays null instead of claiming a handoff', () {
    final records = RunRecords();
    records.input(common: common, id: 7, inputType: 'finger',
      arrivalUs: 1, osEventUs: 2);
    final row = jsonDecode(records.jsonLines()) as Map<String, dynamic>;
    expect(row['frame_id'], isNull);
    expect(row['handoff_us'], isNull);
    expect(row['null_reason']['handoff_us'], 'no rendered cutoff');
  });

  test('unavailable resident memory stays null with its reason', () {
    final records = RunRecords();
    records.frame(common: common, vsyncUs: 90, cutoffUs: 100, inputs: {},
      inputUs: 0, coreUs: 0, drawUs: 0, memoryBytes: null);
    records.timings([timing(90)]);
    final row = jsonDecode(records.jsonLines()) as Map<String, dynamic>;
    expect(row['memory_bytes'], isNull);
    expect(row['null_reason']['memory_bytes'], 'not reported on web');
  });

  test('export writes parseable lines without losing pending frames', () async {
    final records = RunRecords();
    frame(records, 90);
    records.check(common: common, name: 'draw', depth: '1', predictionErrorPx: 2.5);
    final path = (await records.export(timeout: Duration.zero))!;
    final file = File(path);
    try {
      final rows = (await file.readAsLines()).map(jsonDecode).toList();
      expect(rows.length, 2);
      expect(rows.last['prediction_error_px'], 2.5);
      records.timings([timing(90)]);
      expect(records.lines.first['total_us'], 60);
    } finally {
      await file.parent.delete(recursive: true);
    }
  });

  test('deep zoom checks label the half-pixel boundary and export failures', () {
    final records = RunRecords();
    for (final error in [0.0, 0.5, 0.5001, double.infinity, double.nan]) {
      records.check(common: common, name: 'draw', depth: '1e100', errorPx: error);
    }
    final rows = records.jsonLines().trim().split('\n')
      .map((line) => jsonDecode(line) as Map<String, dynamic>).toList();
    expect(rows.map((row) => row['result']), ['pass', 'pass', 'fail', 'fail', 'fail']);
    expect(rows.every((row) => row['kind'] == 'check'), isTrue);
    expect(rows.every((row) => row['name'] == 'draw' && row['depth'] == '1e100'), isTrue);
    expect(rows[1]['error_px'], 0.5);
    expect(rows[2]['error_px'], 0.5001);
    for (final row in rows.skip(3)) {
      expect(row['error_px'], isNull);
      expect(row['null_reason']['error_px'], 'non-finite error');
    }
  });

  test('an aborted window drains its last recorded cutoff before raw export', () async {
    final records = RunRecords();
    frame(records, 90);
    final rawLineCount = records.lines.length;
    await records.drainTimings(pump: (_) async {
      frame(records, 190, cutoffUs: 200);
      records.timings([timing(90)]);
    });
    final rows = records.jsonLines(lineCount: rawLineCount).trim().split('\n')
      .map((line) => jsonDecode(line) as Map<String, Object?>).toList();
    expect(rows, hasLength(1));
    expect(rows.single['timing_status'], 'matched');
    expect(rows.single['cutoff_to_handoff_us'], 80);
    expect(records.lines.last['timing_status'], 'unmatched');
  });

  test('export waits for pending timings and excludes frames pumped while waiting', () async {
    final records = RunRecords();
    records.input(common: common, id: 1, inputType: 'pen',
      arrivalUs: 70, osEventUs: 30);
    frame(records, 90, inputs: {1: 'draw'});
    var pumps = 0;
    final path = (await records.export(pump: (delay) async {
      pumps++;
      expect(records.lines.last['total_us'], isNull);
      await Future<void>.delayed(Duration.zero);
      frame(records, 91, cutoffUs: 200);
      records.timings([timing(90)]);
    }))!;
    final file = File(path);
    try {
      final rows = (await file.readAsLines()).map(jsonDecode).toList();
      expect(pumps, 1);
      expect(rows.length, 2);
      expect(rows.first['handoff_us'], 180);
      expect(rows.last['total_us'], 60);
      expect(rows.last['null_reason'].containsKey('build_us'), isFalse);
      expect(records.lines.last['total_us'], isNull);
    } finally {
      await file.parent.delete(recursive: true);
    }
  });

  test('export gives up after the timeout and retains null timing reasons', () async {
    final records = RunRecords();
    records.input(common: common, id: 1, inputType: 'pen',
      arrivalUs: 70, osEventUs: 30);
    frame(records, 90, inputs: {1: 'draw'});
    var pumps = 0;
    final path = (await records.export(timeout: const Duration(milliseconds: 20),
      pump: (delay) async {
        pumps++;
        await Future<void>.delayed(delay);
      }))!;
    final file = File(path);
    try {
      final rows = (await file.readAsLines()).map(jsonDecode).toList();
      expect(pumps, greaterThan(0));
      expect(rows.first['handoff_us'], isNull);
      expect(rows.first['null_reason']['handoff_us'], 'no FrameTiming contains the cutoff');
      expect(rows.last['build_us'], isNull);
      expect(rows.last['raster_us'], isNull);
      expect(rows.last['null_reason']['build_us'], 'no FrameTiming contains the cutoff');
      records.timings([timing(90)]);
      expect(records.lines.last['total_us'], 60);
    } finally {
      await file.parent.delete(recursive: true);
    }
  });

  test('bounded captures evict orphan pointer strokes while full capture keeps them', () {
    final bounded = RunRecords(maxLines: 8);
    for (var i = 0; i < 64; i++) {
      bounded.input(
        common: common,
        id: i,
        inputType: 'pen',
        phase: 'down',
        pointer: i,
        arrivalUs: i * 10,
        osEventUs: i * 10,
      );
    }
    expect(bounded.retainedCounts['live_pointers'], lessThanOrEqualTo(8));
    expect(bounded.retainedCounts['stroke_samples'], lessThanOrEqualTo(8));

    final full = RunRecords();
    for (var i = 0; i < 16; i++) {
      full.input(
        common: common,
        id: i,
        inputType: 'pen',
        phase: 'down',
        pointer: i,
        arrivalUs: i * 10,
        osEventUs: i * 10,
      );
    }
    expect(full.retainedCounts['live_pointers'], 16);
  });

  test('batched delayed timings preserve per-frame ink path and frame match counts', () {
    final matched = <(int, Object?)>[];
    final records = RunRecords(
      maxLines: 16,
      onMatchedFrame: (row) => matched.add((row['frame_id'] as int, row['ink_path'])),
    );
    records.frame(
      common: common,
      vsyncUs: 100,
      cutoffUs: 110,
      inputs: const {},
      inputUs: 1,
      coreUs: 1,
      drawUs: 1,
      memoryBytes: null,
      inkPath: 'gpuDirect',
    );
    records.frame(
      common: common,
      vsyncUs: 200,
      cutoffUs: 210,
      inputs: const {},
      inputUs: 1,
      coreUs: 1,
      drawUs: 1,
      memoryBytes: null,
      inkPath: 'cpuReadback',
    );
    records.frame(
      common: common,
      vsyncUs: 300,
      cutoffUs: 310,
      inputs: const {},
      inputUs: 1,
      coreUs: 1,
      drawUs: 1,
      memoryBytes: null,
      inkPath: 'vectorFallback',
    );
    records.frame(
      common: common,
      vsyncUs: 400,
      cutoffUs: 410,
      inputs: const {},
      inputUs: 1,
      coreUs: 1,
      drawUs: 1,
      memoryBytes: null,
      inkPath: 'gpuDirect',
    );

    records.timings([
      timing(100, buildStart: 100),
      timing(200, buildStart: 200),
      timing(300, buildStart: 300),
    ]);

    expect(matched, [
      (0, 'gpuDirect'),
        (1, 'cpuReadback'),
      (2, 'vectorFallback'),
    ]);
    expect(records.totalFrames, 4);
    expect(records.matchedFrames, 3);
    expect(records.ambiguousFrames, 0);
  });

  test('frame ID window excludes pre-window and post-window delayed batched timings and reports ambiguous', () {
    final windowMatched = <int>[];
    final windowAmbiguous = <int>[];
    int? startId;
    int? endId;
    final records = RunRecords(
      maxLines: 32,
      onMatchedFrame: (row) {
        final fid = row['frame_id'] as int;
        if (startId != null && fid >= startId && (endId == null || fid < endId)) {
          windowMatched.add(fid);
        }
      },
      onAmbiguousFrame: (row) {
        final fid = row['frame_id'] as int;
        if (startId != null && fid >= startId && (endId == null || fid < endId)) {
          windowAmbiguous.add(fid);
        }
      },
    );

    frame(records, 100, cutoffUs: 110);
    startId = records.totalFrames;
    frame(records, 200, cutoffUs: 210);
    frame(records, 300, cutoffUs: 310);
    frame(records, 300, cutoffUs: 315);
    endId = records.totalFrames;
    frame(records, 400, cutoffUs: 410);

    records.timings([
      timing(100, buildStart: 100),
      timing(200, buildStart: 200),
      timing(300, buildStart: 300),
      timing(400, buildStart: 400),
    ]);

    final expected = endId - startId;
    expect(expected, 3);
    expect(windowMatched, [1]);
    expect(windowAmbiguous, [2, 3]);
    expect(expected - windowMatched.length - windowAmbiguous.length, 0);
  });
}
