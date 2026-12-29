final _targetUs = const Duration(minutes: 30).inMicroseconds;

const _actions = ['stroke', 'undo', 'pan_slow', 'pan_fast', 'zoom'];

class HeavyStressEvidence {
  final _totals = {for (final name in _actions) name: <String, int>{}};

  void record(String name, {
    required int elapsedUs,
    required Iterable<int> frameUs,
    required int canvasFrames,
    required int videoFrames,
    required bool changed,
  }) {
    final totals = _totals[name]!;
    void add(String key, int value) => totals[key] = (totals[key] ?? 0) + value;
    var frames = 0;
    for (final time in frameUs) {
      if (time <= 0) continue;
      frames++;
      add('total_frame_us', time);
      if (time > (totals['max_frame_us'] ?? 0)) totals['max_frame_us'] = time;
    }
    add('attempts', 1);
    add('elapsed_us', elapsedUs);
    add('frames', frames);
    add('canvas_frames', canvasFrames);
    add('video_frames', videoFrames);
    add('without_video', videoFrames == 0 ? 1 : 0);
    add('measured', changed && elapsedUs > 0 && frames > 0 && canvasFrames > 0 ? 1 : 0);
  }

  Map<String, Map<String, int>> snapshot() => {
    for (final entry in _totals.entries) entry.key: {...entry.value},
  };
}

bool _measured(Object? value, int cycles) => switch (value) {
  {
    'attempts': int attempts,
    'measured': int measured,
    'elapsed_us': int elapsed,
    'frames': int frames,
    'max_frame_us': int peak,
    'total_frame_us': int total,
    'canvas_frames': int canvas,
    'video_frames': int video,
  } => attempts == cycles && measured == cycles && elapsed > 0 && frames >= cycles &&
      peak > 0 && total >= peak && canvas >= cycles && video > 0,
  _ => false,
};

bool heavyStressComplete(Map<String, Object?> report) => switch (report) {
  {
    'termination': 'duration_reached',
    'start_us': int start,
    'end_us': int end,
    'active_us': int active,
    'cycles': int cycles,
    'actions': Map<String, Object?> actions,
  } when cycles > 0 && active >= _targetUs && end - start >= active =>
      _actions.every((name) => _measured(actions[name], cycles)),
  _ => false,
};

Future<void> runHeavyStress({
  required int Function() nowUs,
  required HeavyStressEvidence evidence,
  required Future<void> Function() cycle,
  Future<void> Function()? drain,
  required void Function(Map<String, Object?>) checkpoint,
}) async {
  final start = nowUs();
  var active = 0, cycles = 0, lastReport = start;
  void publish(String termination, int at) {
    checkpoint({
      'target_us': _targetUs,
      'start_us': start,
      'last_sample_us': at,
      'end_us': termination == 'running' ? null : at,
      'active_us': active,
      'cycles': cycles,
      'actions': evidence.snapshot(),
      'termination': termination,
    });
    lastReport = at;
  }

  publish('running', start);
  try {
    while (active < _targetUs) {
      final before = nowUs();
      await cycle();
      final after = nowUs();
      if (after <= before) throw StateError('Stress clock did not advance');
      active += after - before;
      cycles++;
      if (active < _targetUs && after - lastReport >= const Duration(seconds: 30).inMicroseconds) {
        publish('running', after);
      }
    }
    await drain?.call();
  } catch (_) {
    publish('error', nowUs());
    rethrow;
  }
  publish('duration_reached', nowUs());
}
