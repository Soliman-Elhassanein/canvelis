import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_metrics.dart';

HeavyFrame _frame(int start, int took) =>
    (startUs: start, buildEndUs: start + took ~/ 2, rasterStartUs: start + took ~/ 2, endUs: start + took);

HeavyLook _look(int at, {String? path, String? recorded, String? workedOut, bool noInk = false, int emptyEmbeds = 0}) =>
    (atUs: at, path: path, recorded: recorded, workedOut: workedOut, noInk: noInk, emptyEmbeds: emptyEmbeds);

void main() {
  test('an action keeps its times, paths and reasons apart', () {
    final score = scoreHeavyAction(
      frames: [for (var i = 0; i < 100; i++) _frame(i * 10000, i < 95 ? 4000 : 9000 + i)],
      looks: [
        _look(1000, path: 'gpuDirect'),
        _look(11000, path: 'mixed', recorded: 'tile_version_mismatch'),
        _look(21000, path: 'mixed', workedOut: 'live_stroke'),
        _look(31000, noInk: true),
        _look(41000, path: 'gpuDirect', emptyEmbeds: 2),
        _look(43000, path: 'cpuReadback', recorded: 'no_shown'),
      ],
      refreshUs: 8333,
      memoryPeakBytes: 7,
    );
    final times = score['frame_time']! as Map;
    expect((times['p50_us'], times['p95_us'], times['p99_us'], times['max_us']), (4000, 4000, 9098, 9099));
    expect(score['late_frames'], 5);
    expect(score['ink_paths'], {'gpuDirect': 2, 'mixed': 2});
    expect(score['missing_samples'], 1);
    expect(score['blank_frames'], 2);
    expect(score['recorded_reasons'], {'tile_version_mismatch': 1});
    expect(score['worked_out_reasons'], {'live_stroke': 1});
    expect(score['memory_peak_bytes'], 7);
  });

  test('a pen lift counts the longest frame after it', () {
    final score = scoreHeavyAction(
      frames: [_frame(0, 50000), _frame(1000000, 3000), _frame(1020000, 90000), _frame(1200000, 2000), _frame(2000000, 60000)],
      looks: const [],
      refreshUs: 8333,
      memoryPeakBytes: null,
      moments: [1000500, 2000000],
    );
    final times = score['frame_time']! as Map;
    expect((times['count'], times['min_us'], times['max_us']), (2, 60000, 90000));
  });

  test('sitting still without a frame gives no times', () {
    final score = scoreHeavyAction(frames: const [], looks: const [], refreshUs: 8333, memoryPeakBytes: null);
    expect(score['frames'], 0);
    expect((score['frame_time']! as Map)['p95_us'], isNull);
  });
}
