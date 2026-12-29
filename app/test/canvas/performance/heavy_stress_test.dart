import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_stress.dart';

void recordCycle(HeavyStressEvidence evidence, {String? missing}) {
  for (final name in ['stroke', 'undo', 'pan_slow', 'pan_fast', 'zoom']) {
    evidence.record(name, elapsedUs: 120, frameUs: name == missing ? [] : [10, 20],
        canvasFrames: 2, videoFrames: 1, changed: true);
  }
}

void main() {
  test('a missing measurement cannot be hidden by later samples', () {
    final evidence = HeavyStressEvidence();
    recordCycle(evidence, missing: 'pan_fast');
    final first = evidence.snapshot();
    recordCycle(evidence);
    expect(first['stroke']!['frames'], 2);
    final pan = evidence.snapshot()['pan_fast']!;
    expect(pan['frames'], 2);
    expect(pan['measured'], 1);
    expect(pan['max_frame_us'], 20);
    expect(pan['elapsed_us'], 240);
  });

  test('timed input without a change or a canvas sample is unmeasured', () {
    final evidence = HeavyStressEvidence();
    for (final changed in [false, true]) {
      evidence.record('undo', elapsedUs: 20, frameUs: [10],
          canvasFrames: changed ? 0 : 1, videoFrames: 1, changed: changed);
    }
    expect(evidence.snapshot()['undo']!['measured'], 0);
  });

  test('final timing drain is excluded from active time', () async {
    var now = 0;
    late Map<String, Object?> last;
    final evidence = HeavyStressEvidence();
    await runHeavyStress(
      nowUs: () => now,
      evidence: evidence,
      cycle: () async {
        now += const Duration(minutes: 30).inMicroseconds;
      },
      drain: () async {
        now += 2000000;
        recordCycle(evidence);
      },
      checkpoint: (report) => last = report,
    );
    expect(last['active_us'], now - 2000000);
    expect(heavyStressComplete(last), isTrue);
    final actions = evidence.snapshot();
    for (final key in ['frames', 'canvas_frames', 'video_frames', 'measured', 'elapsed_us', 'max_frame_us']) {
      final undo = {...actions['undo']!, key: 0};
      expect(heavyStressComplete({...last, 'actions': {...actions, 'undo': undo}}), isFalse, reason: key);
    }
    expect(heavyStressComplete({...last, 'actions': {...actions}..remove('zoom')}), isFalse);
  });

  test('each space gets thirty active minutes excluding checkpoints and setup', () async {
    const minute = Duration.microsecondsPerSecond * 60;
    var now = 123;
    for (final space in ['endless', 'pages']) {
      final start = now;
      final reports = <Map<String, Object?>>[];
      final evidence = HeavyStressEvidence();
      await runHeavyStress(
        evidence: evidence,
        nowUs: () => now,
        cycle: () async {
          recordCycle(evidence);
          now += 7 * minute;
        },
        checkpoint: (report) {
          reports.add(report);
          now += 2 * minute;
        },
      );
      expect(reports.first['start_us'], start);
      expect(reports.first['end_us'], isNull);
      expect(reports.take(reports.length - 1).any(heavyStressComplete), isFalse);
      final last = reports.last;
      expect(last['cycles'], 5, reason: space);
      expect(last['active_us'], 35 * minute);
      expect(last['end_us'], start + 45 * minute);
      expect(heavyStressComplete(last), isTrue);
      for (final partial in [
        {...last, 'active_us': 30 * minute - 1},
        {...last, 'end_us': start + minute},
        {...last, 'termination': 'running'},
        {...last, 'cycles': 0},
        <String, Object?>{},
      ]) {
        expect(heavyStressComplete(partial), isFalse);
      }
    }
  });

  test('failure after the deadline preserves only finished cycles and propagates', () async {
    var now = 0;
    late Map<String, Object?> last;
    await expectLater(
      runHeavyStress(
        evidence: HeavyStressEvidence(),
        nowUs: () => now,
        cycle: () async {
          now += const Duration(minutes: 16).inMicroseconds;
          if (now > const Duration(minutes: 30).inMicroseconds) throw StateError('interrupted');
        },
        checkpoint: (report) => last = report,
      ),
      throwsStateError,
    );
    expect(last['termination'], 'error');
    expect(last['end_us'], now);
    expect(last['active_us'], const Duration(minutes: 16).inMicroseconds);
    expect(last['cycles'], 1);
    expect(heavyStressComplete(last), isFalse);
  });
}
