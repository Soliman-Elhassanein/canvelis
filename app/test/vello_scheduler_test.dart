import 'dart:async';

import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> started;
  late Map<String, Completer<void>> gates;
  late WorkOrder order;
  late VelloScheduler<String> scheduler;

  setUp(() {
    started = [];
    gates = {};
    order = WorkOrder();
    scheduler = VelloScheduler<String>(order, (job) {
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
    final wide = VelloScheduler<String>(order, (job) {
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
    final failing = VelloScheduler<String>(order, (job) async {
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

  group('several kinds of work share one order', () {
    late bool pen;
    late VelloScheduler<String> pages;
    late VelloScheduler<String> saves;

    VelloScheduler<String> lane({int maxActive = 1}) => VelloScheduler(order, (job) {
      started.add(job);
      return (gates[job] = Completer<void>()).future;
    }, maxActive: maxActive);

    setUp(() {
      pen = false;
      order = WorkOrder(penDown: () => pen);
      saves = lane();
      pages = lane();
      scheduler = lane();
    });

    test('what is in view goes first, then what is nearly in view, then previews', () async {
      final previews = lane();
      pages.want(['page', 'page 2'], near: ['next page']);
      scheduler.want(['tile'], near: ['ahead']);
      previews.want(const [], later: ['preview']);
      await pumpEventQueue();
      await finish('tile');
      expect(started, ['page', 'tile'], reason: 'a page in view still waits');
      await finish('page');
      expect(started.skip(2), ['page 2', 'ahead'], reason: 'a page in view and the edge of the canvas');
      await finish('page 2');
      expect(started.skip(4), ['next page', 'preview']);
    });

    test('a save never waits for drawing', () async {
      pages.want(['page', 'page 2'], near: ['next page']);
      saves.want(const [], save: ['save']);
      await pumpEventQueue();
      expect(started, ['page', 'save'], reason: 'a page in view still waits');
      saves.want(const [], save: ['save again']);
      await finish('save');
      expect(started, ['page', 'save', 'save again']);
    });

    test('a save waits for the pen, not for the drawing after it', () async {
      pen = true;
      pages.want(['page', 'page 2']);
      saves.want(const [], save: ['save']);
      await pumpEventQueue();
      expect(started, ['page']);
      pen = false;
      order.start();
      await pumpEventQueue();
      expect(started, ['page', 'save'], reason: 'a page in view still waits');
    });

    test('while the pen is down only what is in view starts', () async {
      pen = true;
      saves.want(const [], save: ['save']);
      scheduler.want(['tile'], near: ['ahead']);
      await pumpEventQueue();
      await finish('tile');
      expect(started, ['tile']);
      pen = false;
      order.start();
      await pumpEventQueue();
      expect(started, ['tile', 'ahead', 'save']);
    });

    test('work for a view that is gone never starts', () async {
      pen = true;
      pages.want(const [], near: ['next page'], later: ['thumbnail']);
      pages.want(const []);
      scheduler.want(const [], near: ['ahead']);
      scheduler.close();
      pen = false;
      order.start();
      await pumpEventQueue();
      expect(started, isEmpty);
    });

    test('saving is never put off for good', () async {
      order = WorkOrder(penDown: () => true, longestWait: const Duration(milliseconds: 20));
      saves = lane()..want(const [], save: ['save']);
      await pumpEventQueue();
      expect(started, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(started, ['save']);
    });

    test('saving never starts inside the call that asks for it', () async {
      saves.want(const [], save: ['save']);
      expect(started, isEmpty);
      await pumpEventQueue();
      expect(started, ['save']);
    });
  });
}
