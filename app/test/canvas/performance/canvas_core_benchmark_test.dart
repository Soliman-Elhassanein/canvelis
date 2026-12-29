import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/canvas_core_benchmark.dart';
import '../../../integration_test/stroke_replay.dart';
import '../../../integration_test/vello_benchmark_metrics.dart' show soakTimestampUs;
import '../../../integration_test/vello_mixed_benchmark.dart' show scoreHandwriting;
import '../../support/render_frames.dart' as frames;

List<ReplayFrame> _replay({int seed = fixtureSeed, int contacts = replayActions}) => [
  for (var stroke = 0; stroke < contacts; stroke++)
    for (var i = 0; i <= replaySamples(seed, stroke); i++)
      {
        'stroke_index': stroke,
        'duration': replayDuration(stroke),
        'stroke_valid': true,
        'pen_arrival_us': i * 18000,
        'pen_phase': i == 0 ? 'down' : i == replaySamples(seed, stroke) ? 'up' : 'move',
        'ink_state': i == replaySamples(seed, stroke) ? 'released' : 'active',
        'sample_index': i,
        'samples': 1,
        'timing_status': 'matched',
        'cutoff_to_handoff_us': 4000,
      },
];

void main() {
  test('soak down, six moves and release stay ordered across contacts', () {
    for (final id in [1, 2, 100000]) {
      expect(soakTimestampUs(id, 7) - soakTimestampUs(id, 0), 28000);
      for (var i = 1; i <= 7; i++) {
        expect(soakTimestampUs(id, i) - soakTimestampUs(id, i - 1), 4000);
      }
      expect(soakTimestampUs(id + 1, 0) - soakTimestampUs(id, 7), 4000);
    }
  });

  test('only mixed_check reduces the two extreme zooms to a single contact', () {
    for (final suite in ['mixed', 'mixed_check']) {
      final counts = [for (final z in [-2, 0, 3]) mixedReplayContacts(z, check: suite == 'mixed_check')];
      expect(counts, suite == 'mixed' ? [30, 30, 30] : [1, 30, 1]);
    }
    for (final seed in [fixtureSeed, 101, 202]) {
      final contact = _replay(seed: seed, contacts: 1);
      ReplayFrame score(bool single) => scoreHandwriting(contact, seed, 'vello_cpu', null,
          requireDirectDraws: false, contacts: single ? 1 : replayActions);
      final check = score(true);
      expect(check['verdict'], 'pass');
      expect(check['replay_contacts'], 1);
      expect(check['frames_total'], replaySamples(seed, 0) + 1);
      expect((check['by_duration']! as Map).keys, ['normal']);
      expect(score(false)['verdict'], 'invalid');
      contact.removeLast();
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

  test('observed cadence flags slow and fast contacts independently of handoff', () {
    final rows = _replay();
    for (final hz in [60, 30, 120]) {
      for (final row in rows) {
        final rate = row['duration'] == 'long' ? hz : replayHz;
        row['pen_arrival_us'] = ((row['sample_index'] as int) * 1000000 / rate).round();
      }
      final expected = hz == replayHz ? 'pass' : 'mismatch';
      expect(replayGroups(rows, fixtureSeed)['long']!.contact['cadence_verdict'], expected);
      for (final result in [
        scoreOperation(rows, actions: 30, handwriting: true),
        scoreHandwriting(rows, fixtureSeed, 'cpu', null, requireDirectDraws: false),
      ]) {
        expect(result['verdict'], 'pass');
        expect(result['replay_contacts'], 30);
        expect(result['cadence_verdict'], expected);
        final groups = result['by_duration']! as Map<String, ReplayFrame>;
        expect(groups['long']!['observed_hz'], hz);
        expect(groups['extreme']!['cadence_verdict'], 'pass');
      }
    }
    for (final row in rows) {
      final time = replayTime(row['sample_index'] as int).inMicroseconds;
      row['pen_arrival_us'] = row['duration'] == 'extreme' ? time * 2 : time;
    }
    final slow = scoreOperation(rows, actions: 30, handwriting: true);
    final extreme = (slow['by_duration']! as Map<String, ReplayFrame>)['extreme']!;
    expect(extreme['observed_contact_us'], 40000000);
    expect(extreme['observed_hz'], closeTo(30, 0.1));
    expect(extreme['cadence_verdict'], 'mismatch');
    expect(slow['cadence_verdict'], 'mismatch');
    expect(slow['verdict'], 'pass');
    rows.last.remove('pen_arrival_us');
    expect(scoreOperation(rows, actions: 30, handwriting: true)['cadence_verdict'], 'invalid');
  });

  test('30 strokes end at the four scheduled durations with one release each', () {
    const bounds = Rect.fromLTWH(0, 0, 320, 500);
    expect(replayActions, 30);
    expect(replayHz, 60);
    expect(replayTime(119), lessThan(const Duration(seconds: 2)));
    for (final seed in [fixtureSeed, 101, 202]) {
      final counts = List.generate(replayActions, (i) => replayStroke(seed, bounds, i).length);
      for (var i = 0; i < 27; i++) {
        final random = math.Random(seed + i)..nextDouble()..nextDouble();
        expect(counts[i], math.min(119, 40 + random.nextInt(81)));
      }
      expect(counts.take(27), everyElement(inInclusiveRange(40, 119)));
      expect(counts.skip(27), [240, 600, 1200]);
      expect(counts.skip(27).map(replayTime), [for (final s in [4, 10, 20]) Duration(seconds: s)]);
    }
    final rows = _replay();
    final groups = replayGroups(rows, fixtureSeed);
    expect(groups.keys, ['normal', 'long', 'very_long', 'extreme']);
    expect(groups.values.map((group) => group.release.length), [27, 1, 1, 1]);
    expect(groups.values.skip(1).map((group) => group.active.length), [240, 600, 1200]);
    expect(groups['extreme']!.release.single, same(rows.last));
    expect(() => replayGroups(rows.sublist(1), fixtureSeed), throwsStateError);
  });

  test('the synthetic schedule and observed pen contact times are separate', () {
    final result = scoreOperation(_replay(), actions: 30, handwriting: true);
    expect(result['replay_clock'], 'synthetic');
    expect(result['replay_seed'], fixtureSeed);
    final groups = result['by_duration']! as Map<String, ReplayFrame>;
    expect(groups.keys, replayDurations);
    expect(groups.values.skip(1).map((group) => group['frames']), [241, 601, 1201]);
    expect(groups['extreme']!['synthetic_contact_us'], 20000000);
    expect(groups['long']!['synthetic_contact_us'], 4000000);
    expect(groups['long']!['observed_contact_us'], 4320000);
  });

  test('a pen sample must join the measured frame and carry matching ink', () {
    final input = <String, Object?>{
      'kind': 'input', 'frame_id': 5, 'input_type': 'pen', 'gesture': 'draw', 'phase': 'down', 'arrival_us': 23,
    };
    for (final live in [frames.box(0, 0, 4, 4), frames.square(0, 0, 4, 4)]) {
      final row = <String, Object?>{'frame_id': 5};
      recordPenEvidence(row, [input], frames.infinite([], live: live));
      expect(row['ink_state'], 'active');
      expect(row['pen_phase'], 'down');
      expect(row['pen_arrival_us'], 23);
    }
    final released = <String, Object?>{'frame_id': 5};
    recordPenEvidence(released, [{...input, 'phase': 'up'}], frames.infinite([]));
    expect(released['ink_state'], 'released');
    final unrelated = <String, Object?>{'frame_id': 6};
    recordPenEvidence(unrelated, [input], frames.infinite([]));
    expect(unrelated.containsKey('ink_state'), isFalse);
  });

  test('a missed budget in one duration cannot hide in the aggregate', () {
    final rows = _replay();
    Map<String, Object?> score() => scoreOperation(rows, actions: 30, handwriting: true);
    expect(score()['verdict'], 'pass');
    for (final row in rows.where((r) => r['stroke_index'] == 27).take(3)) {
      row['cutoff_to_handoff_us'] = 8001;
    }
    final report = score();
    expect(report['p99_us'], 4000);
    final groups = report['by_duration']! as Map<String, ReplayFrame>;
    expect(groups['long']!['p99_us'], 8001);
    expect(groups.values.map((group) => group['actions']), [27, 1, 1, 1]);
    expect(report['verdict'], 'fail');
    for (final row in rows.where((r) => r['stroke_index'] == 27).take(13)) {
      row['cutoff_to_handoff_us'] = 4001;
    }
    expect(score()['verdict'], 'fail');
  });

  test('missing releases, duplicated samples and timing gaps invalidate both scorers', () {
    final rows = _replay();
    void check(String verdict) {
      expect(scoreOperation(rows, actions: 30, handwriting: true)['verdict'], verdict);
      expect(scoreHandwriting(rows, fixtureSeed, 'cpu', null, requireDirectDraws: false)['verdict'], verdict);
    }
    check('pass');
    expect(scoreOperation(rows, actions: 29, handwriting: true)['verdict'], 'invalid');
    expect(scoreHandwriting(rows, fixtureSeed, 'vello_direct', 'GPU', requireDirectDraws: true)['verdict'],
        'ineligible');
    rows.first['ink_state'] = 'released';
    check('invalid');
    rows.first['ink_state'] = 'active';
    rows.last['pen_phase'] = 'cancel';
    check('invalid');
    rows.last['pen_phase'] = 'up';
    rows.first['duration'] = 'long';
    check('invalid');
    rows.first['duration'] = 'normal';
    rows.last['ink_state'] = 'active';
    check('invalid');
    rows.last['ink_state'] = 'released';
    rows.first['pen_phase'] = 'move';
    check('invalid');
    rows.first['pen_phase'] = 'down';
    rows[1]['pen_arrival_us'] = 0;
    check('invalid');
    rows[1]['pen_arrival_us'] = 18000;
    rows.last['stroke_valid'] = false;
    check('invalid');
    rows.last['stroke_valid'] = true;
    rows.last['timing_status'] = 'unmatched';
    check('invalid');
    rows.last['timing_status'] = 'matched';
    rows.last['sample_index'] = 1199;
    check('invalid');
    rows.removeLast();
    check('invalid');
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

  test('stress keeps drag without either pen phase and immediate writing skips drag', () {
    const full = ['no-input redraw', 'pen', 'drag', 'pen after clone'];
    expect(inkLatencyPhases(null), full);
    expect(inkLatencyPhases(10000), full);
    expect(inkLatencyPhases(10000, dragSelection: false), ['no-input redraw', 'pen', 'pen after clone']);
    expect(inkLatencyPhases(100000), ['no-input redraw', 'drag']);
  });

  test('each scene requires every supported operation to pass', () {
    expect(scoreCount(10000, ['pass', 'pass']), 'pending');
    expect(scoreCount(100000, ['pass', null]), 'pending');
    expect(scoreCount(100000, ['pass', 'pass']), 'pass');
    expect(scoreCount(100000, ['pass', 'fail']), 'fail');
  });
}
