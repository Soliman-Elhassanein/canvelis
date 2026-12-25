import 'vello_benchmark_metrics.dart' show summarizeMicros;

typedef HeavyFrame = ({int startUs, int buildEndUs, int rasterStartUs, int endUs});

typedef HeavyLook = ({int atUs, String? path, String? recorded, String? workedOut, bool noInk, int emptyEmbeds});

const _afterMoment = 300000;

Map<String, Object?> scoreHeavyAction({
  required List<HeavyFrame> frames,
  required List<HeavyLook> looks,
  required int refreshUs,
  required int? memoryPeakBytes,
  List<int> moments = const [],
}) {
  int took(HeavyFrame frame) => frame.endUs - frame.startUs;
  int? longestAfter(int moment) => frames
      .where((frame) => frame.buildEndUs >= moment && frame.startUs < moment + _afterMoment)
      .map(took)
      .fold<int?>(null, (longest, time) => longest == null || time > longest ? time : longest);
  final times = moments.isEmpty ? frames.map(took).toList() : [for (final moment in moments) ?longestAfter(moment)];
  final paths = <String, int>{};
  final recorded = <String, int>{};
  final workedOut = <String, int>{};
  void count(Map<String, int> into, String? name) {
    if (name != null) into[name] = (into[name] ?? 0) + 1;
  }

  var missing = 0, blank = 0, next = 0;
  for (final look in looks) {
    if (look.noInk || look.emptyEmbeds > 0) blank++;
    final before = next;
    while (next < frames.length && frames[next].startUs <= look.atUs) {
      next++;
    }
    if (next == before) {
      missing++;
      continue;
    }
    count(paths, look.path);
    count(recorded, look.recorded);
    count(workedOut, look.workedOut);
  }
  return {
    'frames': frames.length,
    'frame_time': summarizeMicros(times),
    if (moments.isNotEmpty) 'frame_time_of': 'the longest frame within 300 ms of each of ${moments.length} moments',
    'build': summarizeMicros([for (final frame in frames) frame.buildEndUs - frame.startUs]),
    'raster': summarizeMicros([for (final frame in frames) frame.endUs - frame.rasterStartUs]),
    'late_frames': frames.where((frame) => took(frame) > refreshUs).length,
    'memory_peak_bytes': memoryPeakBytes,
    'canvas_frames': looks.length,
    'blank_frames': blank,
    'blank_ink_frames': looks.where((look) => look.noInk).length,
    'blank_embed_frames': looks.where((look) => look.emptyEmbeds > 0).length,
    'ink_paths': paths,
    'missing_samples': missing,
    'recorded_reasons': recorded,
    'worked_out_reasons': workedOut,
  };
}

const heavyReasons = {
  'pages',
  'live_stroke',
  'new_edge',
  'dragged_ink',
  'picture_not_ready',
};

List<String> heavyTroubles(Map<String, Object?> heavy) {
  final troubles = [...(heavy['problems']! as List).cast<String>()];
  for (final MapEntry(key: space, value: variants) in (heavy['spaces']! as Map).entries) {
    for (final MapEntry(key: variant, value: result) in (variants as Map).entries) {
      for (final MapEntry(key: action, value: score) in ((result as Map)['actions'] as Map).entries) {
        final where = '$space $variant $action';
        final {'blank_frames': int blank, 'ink_paths': Map paths, 'recorded_reasons': Map recorded, 'worked_out_reasons': Map workedOut} =
            score as Map;
        if (blank > 0) troubles.add('$where: $blank blank frames');
        final slow = paths.entries.where((path) => path.key != 'gpuDirect').fold<int>(0, (sum, path) => sum + (path.value as int));
        final explained = [...recorded.values, ...workedOut.values].fold<int>(0, (sum, count) => sum + (count as int));
        if (slow != explained) troubles.add('$where: $slow frames left the fast path but $explained have a reason');
        for (final reason in workedOut.keys) {
          if (!heavyReasons.contains(reason)) troubles.add('$where: left the fast path because of $reason');
        }
      }
    }
  }
  return troubles;
}
