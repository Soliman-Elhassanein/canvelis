import 'dart:typed_data';

import 'vello_benchmark_metrics.dart' show summarizeMicros;

bool heavyInkVisible(ByteData rgba, {required int width, required int x, required int y}) {
  if (width <= 0 || x < 10 || x + 10 >= width || y < 0 || (y + 1) * width * 4 > rgba.lengthInBytes) return false;
  for (final dx in [-10, 0, 10]) {
    final at = (y * width + x + dx) * 4;
    if (rgba.getUint8(at) < 230 || rgba.getUint8(at + 1) > 25 || rgba.getUint8(at + 2) < 230 || rgba.getUint8(at + 3) != 255) {
      return false;
    }
  }
  return true;
}

class HeavyZoomScore {
  static const requiredZooms = 1000;
  int _attempts = 0;
  int _unchanged = 0;
  int _blank = 0;
  int _missing = 0;
  int _failures = 0;

  void record({required bool changed, required bool? ink}) {
    _attempts++;
    if (!changed) _unchanged++;
    if (ink == null) _missing++;
    if (ink == false) _blank++;
    if (!changed || ink != true) _failures++;
  }

  bool get complete => _attempts == requiredZooms && _failures == 0;

  Map<String, int> toJson() => {
    'attempts': _attempts,
    'samples': _attempts - _missing,
    'unchanged': _unchanged,
    'blank': _blank,
    'capture_failures': _missing,
    'failures': _failures,
  };
}

typedef HeavyFrame = ({int startUs, int buildEndUs, int rasterStartUs, int endUs});

typedef HeavyLook = ({int atUs, String? path, String? recorded, String? workedOut, bool noInk, int emptyEmbeds});

const _afterMoment = 300000;

typedef HeavyVideoFrame = ({int atUs, int shownUs, int mediaUs, int sequence});

bool heavyGpuReleased(Map<String, Object?> stats) =>
    stats['activeTargets'] == 0 &&
    stats['pendingImports'] == 0 &&
    stats['retiredImports'] is int &&
    stats['retiredImports'] == stats['collectedImports'];

bool _advances(HeavyVideoFrame a, HeavyVideoFrame b) =>
    a.sequence > 0 && b.sequence == a.sequence + 1 && b.atUs >= a.atUs &&
    a.shownUs >= 0 && b.shownUs > a.shownUs && a.mediaUs >= 0 && b.mediaUs >= 0 && b.mediaUs != a.mediaUs;

Set<String> heavyCaptureIssues(Map<String, Object?> capture) {
  final issues = <String>{};
  if (capture['clock_valid'] == false) issues.add('invalid capture or missing presentation clock');
  if ((capture['browser_dropped'] ?? 0) != 0) issues.add('browser dropped frames');
  for (final gap in (capture['gaps'] as List?) ?? const []) {
    if (gap['missing_callbacks'] != 0) issues.add('missing presentation callbacks');
    if (gap['missing_reports'] != 0) issues.add('missing capture reports');
    if ((gap['browser_dropped'] ?? 0) != 0) issues.add('browser dropped frames');
  }
  return issues;
}

String _status(List<String> failures, List<String> missing) =>
    failures.isNotEmpty ? 'fail' : missing.isNotEmpty ? 'inconclusive' : 'pass';

Map<String, Object?> scoreHeavyPlayback({
  required List<int> dueUs,
  required List<int> presentedUs,
  required int? dropped,
  required int? lost,
}) {
  final problems = <String>[], missing = <String>[];
  if (dropped == null || dropped < 0) {
    missing.add('missing drop counter');
  } else if (dropped > 0) {
    problems.add('dropped video frames');
  }
  if (lost == null || lost < 0) {
    missing.add('missing loss counter');
  } else if (lost > 0) {
    problems.add('lost video frames');
  }
  bool ordered(List<int> times) {
    for (var i = 1; i < times.length; i++) {
      if (times[i] <= times[i - 1]) return false;
    }
    return times.isNotEmpty && times.first >= 0;
  }
  var late = 0, streak = 0, longest = 0;
  final gaps = <int>[];
  if (dueUs.length < 2 || dueUs.length != presentedUs.length || !ordered(dueUs) || !ordered(presentedUs)) {
    missing.add('incomplete or invalid presentation timeline');
  } else {
    for (var i = 0; i < dueUs.length; i++) {
      if (presentedUs[i] > dueUs[i]) {
        late++;
        streak++;
        if (streak > longest) longest = streak;
      } else {
        streak = 0;
      }
      if (i == 0) continue;
      final gap = presentedUs[i] - presentedUs[i - 1];
      gaps.add(gap);
      if (gap > 2 * (dueUs[i] - dueUs[i - 1]) && !problems.contains('video freeze')) problems.add('video freeze');
    }
    if (late * 1000 > dueUs.length) problems.add('more than 0.1% late video frames');
    if (longest > 1) problems.add('consecutive late video frames');
  }
  return {
    'status': _status(problems, missing), 'problems': problems, 'missing': missing,
    'due': dueUs.length, 'presented': presentedUs.length, 'gap': summarizeMicros(gaps),
    'dropped': dropped, 'lost': lost,
    'late': gaps.isEmpty ? null : late,
    'longest_late': gaps.isEmpty ? null : longest,
  };
}

int? heavyControlStart(List<HeavyVideoFrame> frames, {required int saveStartUs, required int idleStartUs, required int marginUs}) {
  final anchor = frames.where((f) => f.atUs < saveStartUs).lastOrNull;
  if (anchor == null) return null;
  final offset = saveStartUs - anchor.atUs;
  for (final frame in frames) {
    if (frame.atUs < idleStartUs || frame.mediaUs != anchor.mediaUs) continue;
    final start = frame.atUs + offset - marginUs;
    if (start >= idleStartUs) return start;
  }
  return null;
}

Set<String> heavyVideoIssues(Iterable<HeavyVideoFrame> frames, int startUs, int endUs, {int? beforeUs, int? afterUs}) {
  final samples = frames.where((f) => f.atUs >= startUs && f.atUs <= endUs).toList();
  if (samples.isEmpty) return {'no video callbacks'};
  final issues = <String>{};
  final middle = startUs + (endUs - startUs) ~/ 2;
  if (samples.length < 4 || samples[1].atUs >= (beforeUs ?? middle)) issues.add('insufficient leading samples');
  if (samples.length < 4 || samples[samples.length - 2].atUs <= (afterUs ?? middle)) issues.add('insufficient trailing samples');
  void inspect(HeavyVideoFrame a, HeavyVideoFrame b) {
    if (b.sequence > a.sequence + 1) issues.add('missing presentation callbacks');
    if (a.sequence <= 0 || b.sequence <= a.sequence) issues.add('invalid presentation sequence');
    if (a.shownUs < 0 || b.shownUs <= a.shownUs || b.atUs < a.atUs) issues.add('invalid presentation time');
    if (a.mediaUs < 0 || b.mediaUs < 0) issues.add('invalid media time');
    if (b.mediaUs == a.mediaUs) issues.add('frozen media time');
  }

  var longest = 0;
  for (var i = 1; i < samples.length; i++) {
    inspect(samples[i - 1], samples[i]);
    if (!_advances(samples[i - 1], samples[i])) continue;
    final gap = samples[i].shownUs - samples[i - 1].shownUs;
    if (gap > longest) longest = gap;
  }
  if (samples.first.atUs - startUs > longest) issues.add('start gap exceeds observed cadence');
  if (endUs - samples.last.atUs > longest) issues.add('end gap exceeds observed cadence');
  final previous = frames.where((frame) => frame.atUs < startUs).lastOrNull;
  if (samples.first.atUs > startUs) {
    if (previous == null) {
      issues.add('missing start callback');
    } else {
      inspect(previous, samples.first);
    }
  }
  if (samples.last.atUs < endUs) {
    final next = frames.where((frame) => frame.atUs > endUs).firstOrNull;
    if (next == null) {
      issues.add('missing end callback');
    } else {
      inspect(samples.last, next);
    }
  }
  return issues;
}

bool heavyVideoAdvances(Iterable<HeavyVideoFrame> frames, int startUs, int endUs) =>
    heavyVideoIssues(frames, startUs, endUs).isEmpty;

Map<String, Object?> scoreHeavyVideo({
  required List<HeavyVideoFrame> saving,
  required List<HeavyVideoFrame> control,
  required int startUs,
  required int endUs,
  required int windowEndUs,
  required int saves,
  required int controlSaves,
  ({List<int> dueUs, List<int> presentedUs, int? dropped, int? lost})? playback,
}) {
  final problems = <String>[];
  if (saves != 1 || controlSaves != 0 || endUs <= startUs) problems.add('invalid save or control window');
  Map<String, Object?> gaps(String label, List<HeavyVideoFrame> stream) {
    final frames = stream.where((f) => f.atUs >= 0 && f.atUs <= windowEndUs).toList();
    for (final issue in heavyVideoIssues(stream, 0, windowEndUs, beforeUs: startUs, afterUs: endUs)) {
      problems.add('$label: $issue');
    }
    final intervals = <int>[];
    for (var i = 1; i < frames.length; i++) {
      final a = frames[i - 1], b = frames[i];
      if (!_advances(a, b)) continue;
      intervals.add(b.shownUs - a.shownUs);
    }
    return summarizeMicros(intervals);
  }

  final baseline = gaps('control', control);
  final measured = gaps('save', saving);
  final verified = problems.isEmpty;
  final pairs = <Map<String, int>>[];
  if (verified && (measured['p95_us']! as int) * 100 > (baseline['p95_us']! as int) * 105) {
    problems.add('video frame gap p95 exceeded 105% of control');
  }
  final first = saving.lastIndexWhere((frame) => frame.atUs < startUs);
  final match = first < 0 ? -1 : control.indexWhere((frame) => frame.atUs == saving[first].atUs);
  if (first >= 0 && match >= 0) {
    var stalled = false;
    for (var i = first + 1; i < saving.length; i++) {
      final a = saving[i - 1], b = saving[i];
      if (a.atUs > endUs) break;
      final j = match + i - first;
      if (!_advances(a, b)) break;
      if (j >= control.length || !_advances(control[j - 1], control[j]) ||
          control[j - 1].mediaUs != a.mediaUs || control[j].mediaUs != b.mediaUs) {
        problems.add('no matching control phase');
        break;
      }
      final gap = b.shownUs - a.shownUs;
      final normal = control[j].shownUs - control[j - 1].shownUs;
      pairs.add({
        'media_us': a.mediaUs,
        'save_sequence': a.sequence,
        'control_sequence': control[j - 1].sequence,
        'save_gap_us': gap,
        'control_gap_us': normal,
        'added_delay_us': gap - normal,
      });
      if (gap * 100 > normal * 105) stalled = true;
    }
    if (stalled) problems.add('video stalled across save');
  } else if (verified) {
    problems.add('no matching control phase');
  }
  final presentation = playback == null ? null : scoreHeavyPlayback(
    dueUs: playback.dueUs, presentedUs: playback.presentedUs, dropped: playback.dropped, lost: playback.lost,
  );
  if (presentation != null) problems.addAll(presentation['problems']! as List<String>);
  return {
    'presentation_status': presentation?['status'] ?? 'inconclusive',
    'presentation': ?presentation,
    'save_start_us': startUs,
    'save_end_us': endUs,
    'window_end_us': windowEndUs,
    'saves': saves,
    'control_saves': controlSaves,
    'save_gap': measured,
    'control_gap': baseline,
    'matched_intervals': pairs,
    'added_delay_us': !verified || pairs.isEmpty || problems.contains('no matching control phase')
        ? null
        : pairs.map((pair) => pair['added_delay_us']!).reduce((a, b) => a > b ? a : b),
    'problems': problems,
  };
}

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
    'late_frames_of': 'build through raster',
    'memory_peak_bytes': memoryPeakBytes,
    'canvas_frames': looks.length,
    'blank_frames': blank,
    'blank_ink_frames': looks.where((look) => look.noInk).length,
    'blank_embed_frames': looks.where((look) => look.emptyEmbeds > 0).length,
    'ink_paths': paths,
    'missing_samples': missing,
    if (moments.isNotEmpty) 'missing_moments': moments.length - times.length,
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

typedef HeavySoakRun = ({
  String device, String renderer, String space, String workload, Map<String, Object?> result,
});

const _movingActions = {
  'write', 'pen_lift', 'undo', 'pan_slow', 'pan_fast', 'zoom', 'drag_selection', 'drag_image', 'drag_pdf', 'erase',
};

bool _gpuClean(Map gpu) {
  final stats = gpu['post_close'];
  return gpu['post_close_reserved_bytes'] == 0 && stats is Map<String, Object?> && heavyGpuReleased(stats);
}

Set<String> _playbackIssues(Object? action, Map score) {
  final capture = score['video_capture'];
  if (capture is! Map<String, Object?> || const {'zoom', 'pan_slow', 'pan_fast'}.contains(action)) return {};
  return heavyCaptureIssues(capture);
}

Map<String, Object?> scoreHeavySoak(HeavySoakRun run, {
  HeavySoakRun? control,
  List<HeavySoakRun> previous = const [],
}) {
  final problems = <String>[], missing = <String>[];
  final comparisons = <String, Map<String, Object>>{};
  bool matched(HeavySoakRun other) =>
      [run.device, run.renderer, run.workload].every((id) => !const {'', 'unknown', 'unavailable'}.contains(id.trim())) &&
      const {'pages', 'endless'}.contains(run.space) &&
      run.device == other.device && run.renderer == other.renderer &&
      run.workload == other.workload && run.space == other.space;

  Map<String, int>? read(HeavySoakRun sample) {
    if (!matched(sample)) return null;
    final result = sample.result;
    final actions = result['actions'], rss = result['rss_us_bytes'];
    if (actions is! Map || rss is! List || !_movingActions.every(actions.containsKey)) return null;
    final metrics = <String, int>{};
    var activeUs = 0;
    for (final entry in actions.entries) {
      final action = entry.value;
      if (action is! Map || _playbackIssues(entry.key, action).isNotEmpty) return null;
      final duration = action['seconds'], peak = action['memory_peak_bytes'], time = action['frame_time'];
      if (peak is! int || peak <= 0 || time is! Map) return null;
      metrics['${entry.key} peak bytes'] = peak;
      if (entry.key == 'still' && time['count'] == 0) continue;
      final p95 = time['p95_us'], count = time['count'];
      if (duration is! num || !duration.isFinite || duration <= 0 || p95 is! int || p95 <= 0 ||
          count is! int || count <= 0 || action['missing_samples'] != 0 || (action['missing_moments'] ?? 0) != 0) {
        return null;
      }
      if (_movingActions.contains(entry.key)) {
        if (action['frames'] is! int || action['frames'] <= 0 || action['canvas_frames'] is! int ||
            action['canvas_frames'] <= 0 || action['blank_frames'] != 0) {
          return null;
        }
        activeUs += (duration * 1000000).round();
      }
      metrics['${entry.key} p95 us'] = p95;
    }
    if (activeUs < const Duration(minutes: 30).inMicroseconds) return null;
    var first = -1, last = -1, peak = 0;
    for (final row in rss) {
      if (row case [int at, int bytes]) {
        if (at <= last || bytes <= 0 || last >= 0 && at - last > 2000000) return null;
        if (first < 0) first = at;
        last = at;
        if (bytes > peak) peak = bytes;
      } else {
        return null;
      }
    }
    if (last - first < activeUs || rss.length < activeUs ~/ 1000000) return null;
    metrics['rss peak bytes'] = peak;
    if (result['gpu'] case {'direct_reserved_bytes': int bytes} when bytes >= 0) {
      if (!_gpuClean(result['gpu'] as Map)) return null;
      metrics['gpu reserved bytes'] = bytes;
    } else if (sample.renderer != 'cpu') {
      return null;
    }
    return metrics;
  }

  if (run.result['gpu'] case final Map gpu when !_gpuClean(gpu)) {
    if (gpu['post_close_reserved_bytes'] == null || gpu['post_close'] == null) {
      missing.add('missing GPU teardown evidence');
    } else {
      problems.add('incomplete GPU cleanup');
    }
  }
  if (run.result['actions'] case final Map actions) {
    for (final entry in actions.entries) {
      if (entry.value case final Map score) {
        if (score['blank_frames'] case int count when count > 0) problems.add('${entry.key}: blank frames');
        for (final issue in _playbackIssues(entry.key, score)) {
          problems.add('${entry.key}: $issue');
        }
      }
    }
  }
  final measured = read(run);
  final baseline = control == null || identical(control.result, run.result) ? null : read(control);
  if (measured == null || baseline == null || measured.length != baseline.length ||
      !measured.keys.every(baseline.containsKey)) {
    missing.add('matched 30-minute control and action coverage required');
  } else {
    for (final entry in measured.entries) {
      final reference = baseline[entry.key]!;
      comparisons[entry.key] = {
        'control': reference, 'measured': entry.value, 'above_control': entry.value > reference,
      };
      if (entry.value * 100 > reference * 105) problems.add('${entry.key} exceeded 105% of control');
    }
  }
  final retained = <int>[];
  final seen = Set<Map<String, Object?>>.identity();
  for (final sample in [...previous, run]) {
    final bytes = sample.result['post_close_rss_bytes'];
    if (!seen.add(sample.result) || bytes is! int || bytes <= 0 || read(sample) == null) {
      retained.clear();
      continue;
    }
    retained.add(bytes);
    final n = retained.length;
    if (n >= 3 && retained[n - 3] < retained[n - 2] && retained[n - 2] < bytes) {
      problems.add('sustained RSS growth after teardown');
      break;
    }
  }
  if (retained.length < 3) missing.add('three comparable teardowns required');
  return {
    'scope': 'memory, teardown and action frame p95',
    'status': _status(problems, missing), 'problems': problems, 'missing': missing,
    'comparisons': comparisons, 'post_close_rss_bytes': retained,
  };
}

List<String> heavyTroubles(Map<String, Object?> heavy) {
  final troubles = [...(heavy['problems']! as List).cast<String>()];
  for (final MapEntry(key: space, value: variants) in (heavy['spaces']! as Map).entries) {
    for (final MapEntry(key: variant, value: result) in (variants as Map).entries) {
      if (result['gpu'] case final Map gpu when !_gpuClean(gpu)) {
        troubles.add('$space $variant: GPU cleanup incomplete or missing');
      }
      for (final MapEntry(key: action, value: score) in ((result as Map)['actions'] as Map).entries) {
        final where = '$space $variant $action';
        final {'blank_frames': int blank, 'ink_paths': Map paths, 'recorded_reasons': Map recorded, 'worked_out_reasons': Map workedOut} =
            score as Map;
        for (final issue in _playbackIssues(action, score)) {
          if (!troubles.contains('$where: $issue')) troubles.add('$where: $issue');
        }
        if (blank > 0) troubles.add('$where: $blank blank frames');
        if (action != 'still' && (score['frames'] == 0 || score['canvas_frames'] == 0)) {
          troubles.add('$where: no frame or canvas samples');
        }
        if (score['missing_samples'] != 0 || (score['missing_moments'] ?? 0) != 0) {
          troubles.add('$where: missing samples');
        }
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
