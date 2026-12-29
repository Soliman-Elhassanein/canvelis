import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/canvas_core_benchmark.dart';
import '../../../integration_test/stroke_replay.dart';
import '../../../integration_test/vello_mixed_benchmark.dart' show scoreHandwriting;
import '../../support/render_frames.dart' show box, infinite, square;

void main() {
  test('mixed check shortens only the two zoom extremes', () {
    for (final suite in ['mixed', 'mixed_check']) {
      final counts = [for (final zoom in [-2, 0, 3]) mixedReplayContacts(zoom, check: suite == 'mixed_check')];
      expect(counts, suite == 'mixed_check' ? [1, 30, 1] : [30, 30, 30]);
    }
  });

  test('a diagnostic contact must include every frame and cannot score as full replay', () {
    for (final seed in [101, 202]) {
      final samples = replaySamples(seed, 0);
      final frames = <ReplayFrame>[
        for (var i = 0; i <= samples; i++)
          {'stroke_index': 0, 'sample_index': i, 'duration': 'normal', 'samples': 1, 'timing_status': 'matched',
            'pen_arrival_us': replayTime(i).inMicroseconds, 'stroke_valid': true, 'cutoff_to_handoff_us': 4000,
            'pen_phase': i == 0 ? 'down' : i == samples ? 'up' : 'move',
            'ink_state': i == samples ? 'released' : 'active'},
      ];
      ReplayFrame score(bool single) => scoreHandwriting(frames, seed, 'vello_cpu', null,
        requireDirectDraws: false, contacts: single ? 1 : replayActions);
      final check = score(true);
      expect(check['verdict'], 'pass');
      expect(check['replay_contacts'], 1);
      expect(check['frames_total'], samples + 1);
      expect((check['by_duration']! as Map<String, ReplayFrame>).keys, ['normal']);
      expect(score(false)['verdict'], 'invalid');
      frames.removeLast();
      expect(score(true)['verdict'], 'invalid');
    }
  });

  test('replay waits only for time left after the frame and rebases after a stall', () {
    final pacer = ReplayPacer();
    expect(pacer.delay(0, 0), Duration.zero);
    expect(pacer.delay(1, 8333), const Duration(microseconds: 4168));
    expect(pacer.delay(2, 33333), Duration.zero);
    expect(pacer.delay(3, 95000), Duration.zero);
    expect(pacer.delay(4, 103000), const Duration(microseconds: 4501));
  });

  test('30 strokes at 60 Hz end with four, ten and twenty second holds', () {
    const bounds = Rect.fromLTWH(0, 0, 320, 200);
    final counts = List.generate(replayActions, (i) => replayStroke(fixtureSeed, bounds, i).length);
    for (final seed in [42, 101, 202]) {
      for (var i = 0; i < 27; i++) {
        final random = math.Random(seed + i)..nextDouble()..nextDouble();
        expect(replayStroke(seed, bounds, i), hasLength(math.min(119, 40 + random.nextInt(81))));
      }
    }
    expect(counts.take(27), everyElement(inInclusiveRange(40, 119)));
    expect(counts.skip(27), [240, 600, 1200]);
    expect(counts.skip(27).map(replayTime), [for (final s in [4, 10, 20]) Duration(seconds: s)]);
    expect(replayTime(119), lessThan(const Duration(seconds: 2)));
  });

  test('pen evidence requires a joined draw and distinguishes active ink from release', () {
    final input = <String, Object?>{'kind': 'input', 'frame_id': 5, 'input_type': 'pen', 'gesture': 'draw', 'phase': 'down'};
    for (final mesh in [box(0, 0, 4, 4), square(0, 0, 4, 4)]) {
      final row = <String, Object?>{'frame_id': 5};
      recordPenEvidence(row, [input], infinite([], live: mesh));
      expect(row['ink_state'], 'active');
      expect(row['pen_phase'], 'down');
    }
    final released = <String, Object?>{'frame_id': 5};
    recordPenEvidence(released, [{...input, 'phase': 'up'}], infinite([]));
    expect(released['ink_state'], 'released');
    final unrelated = <String, Object?>{'frame_id': 6};
    recordPenEvidence(unrelated, [input], infinite([]));
    expect(unrelated.containsKey('ink_state'), isFalse);
  });

  test('each duration must meet the budget with all samples and releases', () {
    final frames = <ReplayFrame>[
      for (var i = 0; i < 30; i++)
        for (var j = 0; j <= replaySamples(fixtureSeed, i); j++)
          {'stroke_index': i, 'sample_index': j, 'duration': replayDuration(i), 'samples': 1, 'timing_status': 'matched',
            'pen_arrival_us': replayTime(j).inMicroseconds,
            'pen_phase': j == 0 ? 'down' : j == replaySamples(fixtureSeed, i) ? 'up' : 'move',
            'ink_state': j == replaySamples(fixtureSeed, i) ? 'released' : 'active',
            'cutoff_to_handoff_us': 4000},
    ];
    ReplayFrame score({int actions = 30}) => scoreOperation(frames, actions: actions, handwriting: true);
    final result = score();
    expect(result['verdict'], 'pass');
    final groups = result['by_duration']! as Map<String, ReplayFrame>;
    expect(groups.keys, ['normal', 'long', 'very_long', 'extreme']);
    expect(groups.values.map((row) => row['actions']), [27, 1, 1, 1]);
    expect(groups.values.skip(1).map((row) => row['frames']), [241, 601, 1201]);
    expect(groups['extreme']!['synthetic_contact_us'], 20000000);
    expect(result['cadence_verdict'], 'pass');
    for (final row in frames.where((row) => row['stroke_index'] == 29)) {
      row['pen_arrival_us'] = replayTime(row['sample_index'] as int).inMicroseconds * 2;
    }
    final slow = score();
    final extreme = (slow['by_duration']! as Map<String, ReplayFrame>)['extreme']!;
    expect(extreme['observed_contact_us'], 40000000);
    expect(extreme['observed_hz'], closeTo(30, 0.1));
    expect(extreme['cadence_verdict'], 'mismatch');
    expect(slow['cadence_verdict'], 'mismatch');
    expect(slow['verdict'], 'pass');
    for (final row in frames.where((row) => row['stroke_index'] == 29)) {
      row['pen_arrival_us'] = replayTime(row['sample_index'] as int).inMicroseconds;
    }
    for (final entry in {'duration': 'long', 'pen_phase': 'cancel', 'ink_state': 'active', 'pen_arrival_us': 0, 'stroke_valid': false}.entries) {
      final original = frames.last[entry.key];
      frames.last[entry.key] = entry.value;
      expect(score()['verdict'], 'invalid');
      frames.last[entry.key] = original;
    }
    frames.first['ink_state'] = 'released';
    expect(score()['verdict'], 'invalid');
    frames.first['ink_state'] = 'active';
    expect(score(actions: 29)['verdict'], 'invalid');
    final long = frames.where((row) => row['stroke_index'] == 27).take(13);
    for (final row in long) {
      row['cutoff_to_handoff_us'] = 4001;
    }
    expect(score()['verdict'], 'fail');
    for (final row in long) {
      row['cutoff_to_handoff_us'] = 4000;
    }
    frames.last['sample_index'] = 1199;
    expect(score()['verdict'], 'invalid');
    frames.removeLast();
    expect(score()['verdict'], 'invalid');
  });

  test('handwriting runs only at 10k while both scenes retain camera operations', () {
    expect(benchmarkCases(0, ''), {
      10000: [Operation.draw, Operation.pan, Operation.zoom],
      100000: [Operation.pan, Operation.zoom],
    });
    expect(benchmarkCases(0, 'draw'), {10000: [Operation.draw]});
    expect(benchmarkCases(10000, 'draw'), {10000: [Operation.draw]});
    expect(benchmarkCases(100000, ''), {100000: [Operation.pan, Operation.zoom]});
    expect(benchmarkCases(100000, 'pan'), {100000: [Operation.pan]});
    expect(() => benchmarkCases(100000, 'draw'), throwsArgumentError);
    expect(() => benchmarkCases(1, ''), throwsArgumentError);
    expect(() => benchmarkCases(0, 'unknown'), throwsArgumentError);
  });

  test('stress keeps drag timing without either handwriting phase', () {
    const all = ['no-input redraw', 'pen', 'drag', 'pen after clone'];
    expect(steadyInkPhases(10000), all);
    expect(steadyInkPhases(null), all);
    expect(steadyInkPhases(100000), ['no-input redraw', 'drag']);
  });

  test('each scene requires every supported operation to pass', () {
    expect(scoreCount(10000, ['pass', 'pass']), 'pending');
    expect(scoreCount(100000, ['pass', null]), 'pending');
    expect(scoreCount(100000, ['pass', 'pass']), 'pass');
    expect(scoreCount(100000, ['pass', 'fail']), 'fail');
  });
}
