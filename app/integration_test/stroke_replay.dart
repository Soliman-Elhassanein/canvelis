import 'dart:math' as math;
import 'dart:ui';

const replayActions = 30;
const replayHz = 60;
final replayInterval = replayTime(1);
const replayDurations = ['normal', 'long', 'very_long', 'extreme'];

int mixedReplayContacts(int zoom, {required bool check}) => check && zoom != 0 ? 1 : replayActions;

Duration replayTime(int sample) => Duration(microseconds: (sample * 1000000 / replayHz).round());

class ReplayPacer {
  final _clock = Stopwatch()..start();
  int _originUs = 0;

  Duration delay(int sample, int elapsedUs) {
    final targetUs = replayTime(sample).inMicroseconds;
    final remaining = _originUs + targetUs - elapsedUs;
    if (remaining < -replayInterval.inMicroseconds) {
      _originUs = elapsedUs - targetUs;
    }
    return Duration(microseconds: math.max(0, remaining - replayInterval.inMicroseconds ~/ 4));
  }

  Future<void> beforeSample(int sample) async {
    final wait = delay(sample, _clock.elapsedMicroseconds);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }
}

String replayDuration(int stroke) => switch (stroke) {
  27 => 'long',
  28 => 'very_long',
  29 => 'extreme',
  _ => 'normal',
};

int replaySamples(int seed, int stroke) =>
    _sampleCount(math.Random(seed + stroke)..nextDouble()..nextDouble(), stroke);

int _sampleCount(math.Random random, int stroke) => switch (stroke) {
  27 => 240,
  28 => 600,
  29 => 1200,
  _ => math.min(119, 40 + random.nextInt(81)),
};

typedef ReplayFrame = Map<String, Object?>;

Map<String, Object?> scoreReplay(List<ReplayFrame> frames, int seed,
    Map<String, Object?> Function(List<ReplayFrame>, int, int) score, {int contacts = replayActions}) {
  if (contacts != 1 && contacts != replayActions) throw ArgumentError.value(contacts, 'contacts');
  final groups = <String, Map<String, Object?>>{};
  var offset = 0;
  for (final label in replayDurations) {
    final strokes = Iterable<int>.generate(contacts).where((i) => replayDuration(i) == label);
    if (strokes.isEmpty) continue;
    final start = offset;
    var complete = true;
    var elapsedUs = 0;
    var syntheticUs = 0;
    for (final stroke in strokes) {
      final samples = replaySamples(seed, stroke);
      syntheticUs += replayTime(samples).inMicroseconds;
      int? downUs;
      int? previousUs;
      for (var sample = 0; sample <= samples; sample++, offset++) {
        if (offset >= frames.length) {
          complete = false;
          continue;
        }
        final row = frames[offset];
        final arrival = row['pen_arrival_us'];
        if (arrival is int && (previousUs == null || arrival > previousUs)) {
          if (sample == 0) downUs = arrival;
          if (sample == samples && downUs != null) elapsedUs += arrival - downUs;
          previousUs = arrival;
        } else {
          complete = false;
        }
        final phase = sample == 0 ? 'down' : sample == samples ? 'up' : 'move';
        if (row['stroke_valid'] == false || row['pen_phase'] != phase || row['ink_state'] != (sample == samples ? 'released' : 'active') ||
            row['stroke_index'] != stroke || row['sample_index'] != sample || row['duration'] != label ||
            row['samples'] != 1 || row['timing_status'] != 'matched') {
          complete = false;
        }
      }
    }
    final expected = offset - start;
    final rows = frames.skip(start).take(expected).toList();
    final metrics = score(rows, strokes.length, expected);
    final observedHz = complete ? (expected - strokes.length) * 1000000 / elapsedUs : null;
    groups[label] = {
      ...metrics,
      'synthetic_contact_us': syntheticUs,
      'observed_contact_us': complete ? elapsedUs : null,
      'observed_hz': observedHz,
      'cadence_verdict': observedHz == null ? 'invalid' :
          (observedHz - replayHz).abs() <= replayHz * 0.05 ? 'pass' : 'mismatch',
      'expected_samples': expected - strokes.length,
      'expected_releases': strokes.length,
      if (!complete) 'verdict': 'invalid',
      if (!complete && metrics.containsKey('timing_verdict')) 'timing_verdict': 'invalid',
    };
  }
  final result = score(frames, contacts, offset);
  Object? combined(String key) {
    final verdicts = groups.values.map((group) => group[key]);
    if (frames.length != offset || verdicts.contains('invalid')) return 'invalid';
    if (result[key] != 'pass') return result[key];
    return verdicts.firstWhere((v) => v != 'pass', orElse: () => 'pass');
  }
  return {
    ...result,
    'replay_hz': replayHz,
    'replay_clock': 'synthetic',
    'replay_seed': seed,
    'replay_contacts': contacts,
    'by_duration': groups,
    'cadence_verdict': frames.length != offset || groups.values.any((g) => g['cadence_verdict'] == 'invalid')
        ? 'invalid' : groups.values.any((g) => g['cadence_verdict'] == 'mismatch') ? 'mismatch' : 'pass',
    'verdict': combined('verdict'),
    if (result.containsKey('timing_verdict')) 'timing_verdict': combined('timing_verdict'),
  };
}

List<Offset> replayStroke(int seed, Rect bounds, int stroke, {bool rasterEdit = false}) {
  final random = math.Random(seed + stroke);
  final cell = stroke * 17 % 30;
  var point = Offset(
    bounds.left + (cell % 6 + random.nextDouble()) / 6 * bounds.width,
    bounds.top + (cell ~/ 6 + random.nextDouble()) / 5 * bounds.height);
  final count = rasterEdit ? 40 + random.nextInt(81) : _sampleCount(random, stroke);
  var angle = random.nextDouble() * 2 * math.pi;
  return List.generate(count, (i) {
    if (i == 0 || i % 19 >= 16) return point;
    angle += i % 13 == 0
      ? (random.nextBool() ? 1 : -1) * math.pi * (0.5 + random.nextDouble() * 0.5)
      : (random.nextDouble() - 0.5) * 0.35;
    final step = 3 + random.nextDouble() * 3;
    var dx = math.cos(angle) * step;
    var dy = math.sin(angle) * step;
    if (point.dx + dx < bounds.left || point.dx + dx > bounds.right) {
      dx = -dx;
      angle = math.pi - angle;
    }
    if (point.dy + dy < bounds.top || point.dy + dy > bounds.bottom) {
      dy = -dy;
      angle = -angle;
    }
    point += Offset(dx, dy);
    return point;
  });
}
