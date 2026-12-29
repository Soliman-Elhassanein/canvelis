import 'dart:math' as math;

const velloStrictP95BudgetUs = 8333;

int soakTimestampUs(int stroke, int sample) => stroke * 32000 + sample * 4000;

const _softwareAdapterTokens = [
  'llvmpipe',
  'swiftshader',
  'lavapipe',
  'softpipe',
  'software',
  'warp',
  'microsoft basic render',
  'cpu',
];

bool isSoftwareAdapter(String? adapter) {
  if (adapter == null || adapter.trim().isEmpty) return false;
  final lower = adapter.toLowerCase();
  return _softwareAdapterTokens.any(lower.contains);
}

Map<String, Object?> summarizeMicros(List<int> values) {
  if (values.isEmpty) {
    return {
      'count': 0,
      'min_us': null,
      'p50_us': null,
      'p95_us': null,
      'p99_us': null,
      'max_us': null,
      'mean_us': null,
    };
  }
  final sorted = List<int>.of(values)..sort();
  int pct(int p) {
    final idx = ((sorted.length * p + 99) ~/ 100 - 1).clamp(
      0,
      sorted.length - 1,
    );
    return sorted[idx];
  }

  final sum = sorted.fold<int>(0, (a, b) => a + b);
  return {
    'count': sorted.length,
    'min_us': sorted.first,
    'p50_us': pct(50),
    'p95_us': pct(95),
    'p99_us': pct(99),
    'max_us': sorted.last,
    'mean_us': (sum / sorted.length).round(),
  };
}

String? inkPathOf(Map<String, Object?> frame) =>
    switch (frame['actual_ink_path'] ?? frame['ink_path'] ?? frame['actual_renderer']) {
      'unknown' => 'unavailable',
      final String path => path,
      _ => null,
    };

Map<String, Object?> scoreVelloOperation(
  List<Map<String, Object?>> frames, {
  required String rendererMode,
  required String timingSource,
  int budgetP95Us = velloStrictP95BudgetUs,
  int minMatchedFrames = 1,
  int? expectedActionFrames,
  bool requireDirectDraws = true,
  String? adapter,
  String? error,
}) {
  final endToEnd = <int>[];
  final build = <int>[];
  final raster = <int>[];
  final total = <int>[];
  final coreStage = <int>[];
  final inputStage = <int>[];
  final drawStage = <int>[];
  final shellStage = <int>[];
  final tileCounts = <int>[];
  final inkPaths = <String, int>{};
  final compositionPaths = <String, int>{};
  var directFrames = 0;
  var withoutPath = 0;
  var unmatched = 0;
  var ambiguous = 0;

  for (final frame in frames) {
    if (frame['visible_tiles'] case final int tc when tc >= 0) {
      tileCounts.add(tc);
    }

    final status = frame['timing_status'];
    final e2e = frame['cutoff_to_handoff_us'];
    if (status == 'ambiguous') {
      ambiguous++;
    } else if (status == 'matched' && e2e is int && e2e >= 0) {
      endToEnd.add(e2e);
      if (inkPathOf(frame) case final ink?) {
        inkPaths[ink] = (inkPaths[ink] ?? 0) + 1;
      } else {
        withoutPath++;
      }
      if (frame['composition_path'] case final String comp) {
        compositionPaths[comp] = (compositionPaths[comp] ?? 0) + 1;
      }
      if (frame['direct_used'] == true) directFrames++;
      if (frame['build_us'] case final int b when b >= 0) build.add(b);
      if (frame['raster_us'] case final int r when r >= 0) raster.add(r);
      if (frame['total_us'] case final int t when t >= 0) total.add(t);
      if (frame['core_us'] case final int c when c >= 0) coreStage.add(c);
      if (frame['input_us'] case final int i when i >= 0) inputStage.add(i);
      if (frame['draw_us'] case final int d when d >= 0) drawStage.add(d);
      if (frame['shell_us'] case final int s when s >= 0) shellStage.add(s);
    } else {
      unmatched++;
    }
  }

  final e2eStats = summarizeMicros(endToEnd);
  final buildStats = summarizeMicros(build);
  final rasterStats = summarizeMicros(raster);
  final totalStats = summarizeMicros(total);
  final coreStats = summarizeMicros(coreStage);
  final inputStats = summarizeMicros(inputStage);
  final drawStats = summarizeMicros(drawStage);
  final shellStats = summarizeMicros(shellStage);
  final tilesSummary = summarizeMicros(tileCounts);
  final p95 = e2eStats['p95_us'] as int?;
  final software = isSoftwareAdapter(adapter);
  final missingActionFrames =
      expectedActionFrames != null && frames.length < expectedActionFrames;

  final String timingVerdict;
  if (error != null) {
    timingVerdict = 'error';
  } else if (endToEnd.length < minMatchedFrames ||
      missingActionFrames ||
      unmatched > 0 ||
      ambiguous > 0 ||
      p95 == null) {
    timingVerdict = 'invalid';
  } else if (p95 <= budgetP95Us) {
    timingVerdict = 'pass';
  } else {
    timingVerdict = 'fail';
  }

  final eligibilityErrors = <String>[];
  String gpuEligibility = 'not_applicable';
  if (rendererMode == 'vello_direct') {
    if (adapter == null || adapter.trim().isEmpty) {
      eligibilityErrors.add('missing_adapter');
    } else if (software) {
      eligibilityErrors.add('software_adapter');
    }
    if (requireDirectDraws && directFrames == 0) {
      eligibilityErrors.add('no_direct_draws');
    }
    if (missingActionFrames) {
      eligibilityErrors.add('missing_action_frames');
    }
    if (unmatched > 0 || ambiguous > 0) {
      eligibilityErrors.add('incomplete_frame_timings');
    }
    gpuEligibility = eligibilityErrors.isEmpty ? 'eligible' : 'ineligible';
  }

  final String verdict;
  if (timingVerdict != 'pass') {
    verdict = timingVerdict;
  } else if (gpuEligibility == 'ineligible') {
    verdict = 'ineligible';
  } else {
    verdict = 'pass';
  }

  return {
    'verdict': verdict,
    'timing_verdict': timingVerdict,
    'gpu_eligibility': gpuEligibility,
    'eligibility_errors': eligibilityErrors,
    'budget_p95_us': budgetP95Us,
    'renderer_mode': rendererMode,
    'timing_source': timingSource,
    'adapter': adapter,
    'software_adapter': software,
    'frames_total': frames.length,
    'expected_action_frames': expectedActionFrames,
    'valid_samples': endToEnd.length,
    'unmatched_samples': unmatched,
    'ambiguous_samples': ambiguous,
    'missing_samples': unmatched + ambiguous,
    'actual_ink_paths': inkPaths,
    'composition_paths': compositionPaths,
    'direct_frames': directFrames,
    'gpu_readback_frames': inkPaths['gpuReadback'] ?? 0,
    'cpu_readback_frames': inkPaths['cpuReadback'] ?? 0,
    'mixed_frames': inkPaths['mixed'] ?? 0,
    'unavailable_frames': inkPaths['unavailable'] ?? 0,
    'vector_fallback_frames': inkPaths['vectorFallback'] ?? 0,
    'frames_without_path': withoutPath,
    'end_to_end': e2eStats,
    'build': buildStats,
    'core': coreStats,
    'input': inputStats,
    'draw': drawStats,
    'shell': shellStats,
    'raster': rasterStats,
    'total': totalStats,
    'visible_tiles': {
      'min': tilesSummary['min_us'],
      'p50': tilesSummary['p50_us'],
      'p95': tilesSummary['p95_us'],
      'max': tilesSummary['max_us'],
    },
    'error': error,
  };
}

String fnv1a64Hex(List<int> bytes) {
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = (BigInt.one << 64) - BigInt.one;
  for (final b in bytes) {
    hash = ((hash ^ BigInt.from(b & 0xff)) * prime) & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

Map<String, Object?> summarizeMemorySoak(List<(double, int)> samples) {
  if (samples.isEmpty) {
    return {
      'samples': 0,
      'start_bytes': null,
      'peak_bytes': null,
      'end_bytes': null,
      'delta_bytes': null,
      'slope_bytes_per_min': null,
    };
  }
  final start = samples.first.$2;
  final end = samples.last.$2;
  var peak = start;
  for (final (_, bytes) in samples) {
    peak = math.max(peak, bytes);
  }
  double? slopePerMin;
  if (samples.length >= 2) {
    final window = samples.length >= 4
        ? samples.sublist(samples.length ~/ 2)
        : samples;
    final n = window.length.toDouble();
    var sumX = 0.0, sumY = 0.0, sumXY = 0.0, sumXX = 0.0;
    for (final (sec, bytes) in window) {
      final min = sec / 60.0;
      final y = bytes.toDouble();
      sumX += min;
      sumY += y;
      sumXY += min * y;
      sumXX += min * min;
    }
    final denom = n * sumXX - sumX * sumX;
    if (denom.abs() > 1e-9) {
      slopePerMin = (n * sumXY - sumX * sumY) / denom;
    }
  }
  return {
    'samples': samples.length,
    'start_bytes': start,
    'peak_bytes': peak,
    'end_bytes': end,
    'delta_bytes': end - start,
    'slope_bytes_per_min': slopePerMin?.round(),
  };
}

int? matchedActionToRasterUs(
  Map<String, Object?>? frame,
  int actionDispatchUs,
) {
  if (frame == null) return null;
  if (frame['timing_status'] != 'matched') return null;
  final cutoff = frame['cutoff_us'];
  final rasterFinish = frame['raster_finish_us'];
  if (cutoff is! int || rasterFinish is! int) return null;
  if (actionDispatchUs > cutoff || cutoff > rasterFinish) return null;
  return rasterFinish - actionDispatchUs;
}

int? matchedActionToCutoffUs(
  Map<String, Object?>? frame,
  int actionDispatchUs,
) {
  if (frame == null) return null;
  if (frame['timing_status'] != 'matched') return null;
  final cutoff = frame['cutoff_us'];
  final rasterFinish = frame['raster_finish_us'];
  if (cutoff is! int || rasterFinish is! int) return null;
  if (actionDispatchUs > cutoff || cutoff > rasterFinish) return null;
  return cutoff - actionDispatchUs;
}
