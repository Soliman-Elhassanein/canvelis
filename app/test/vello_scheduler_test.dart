import 'dart:async';

import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> started;
  late Map<String, Completer<void>> gates;
  late VelloScheduler<String> scheduler;

  setUp(() {
    started = [];
    gates = {};
    scheduler = VelloScheduler<String>((job) {
      started.add(job);
      return (gates[job] = Completer<void>()).future;
    }, maxActive: 2, maxWaiting: 3);
  });

  Future<void> finish(String job) async {
    gates[job]!.complete();
    await pumpEventQueue();
  }

  test('runs the most important jobs first, a bounded number at a time', () async {
    scheduler.want(['a', 'b', 'c', 'd']);
    expect(started, ['a', 'b']);
    expect((scheduler.running, scheduler.waiting), (2, 1), reason: 'only three may wait');
    await finish('b');
    expect(started, ['a', 'b', 'c']);
    await finish('a');
    await finish('c');
    expect(scheduler.idle, isTrue);
  });

  test('the latest view replaces waiting jobs and keeps running ones', () async {
    scheduler.want(['a', 'b', 'old']);
    scheduler.want(['b', 'new', 'a']);
    expect(started, ['a', 'b'], reason: 'running jobs are not started twice');
    await finish('a');
    expect(started.last, 'new', reason: 'the stale waiting job is gone');
    await finish('b');
    await finish('new');
    expect(started, isNot(contains('old')));
    expect(scheduler.idle, isTrue);
  });

  test('every job of a stable view runs even when the view is resent each frame', () async {
    final jobs = [for (var i = 0; i < 20; i++) 'tile $i'];
    final wide = VelloScheduler<String>((job) {
      started.add(job);
      return (gates[job] = Completer<void>()).future;
    }, maxActive: 2);
    for (var frame = 0; frame < 40 && started.length < jobs.length; frame++) {
      wide.want(jobs.where((j) => !gates.containsKey(j) || !gates[j]!.isCompleted));
      for (final job in [...started]) {
        if (!gates[job]!.isCompleted) gates[job]!.complete();
      }
      await pumpEventQueue();
    }
    expect(started.toSet(), jobs.toSet());
  });

  test('a failing job frees its slot', () async {
    final failing = VelloScheduler<String>((job) async {
      started.add(job);
      if (job == 'bad') throw StateError('raster failed');
    }, maxActive: 1);
    await runZonedGuarded(() async {
      failing.want(['bad', 'good']);
      await pumpEventQueue();
    }, (_, _) {});
    expect(started, ['bad', 'good']);
    expect(failing.idle, isTrue);
  });

  test('a closed scheduler starts nothing more', () async {
    scheduler.want(['a', 'b', 'c']);
    scheduler.close();
    await finish('a');
    scheduler.want(['d']);
    expect(started, ['a', 'b']);
    expect(scheduler.waiting, 0);
  });
}
