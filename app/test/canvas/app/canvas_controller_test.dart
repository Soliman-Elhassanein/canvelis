import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/values.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../../support/controller_replay.dart';
import '../../support/controller_sequences.dart';
import '../../support/fake_engine.dart';
import '../../support/memory_store.dart';

void main() {
  final scenarios = [
    for (final file in Directory(sequencesDir).listSync().whereType<File>())
      if (file.path.endsWith('.json')) file.uri.pathSegments.last.replaceAll('.json', ''),
  ]..sort();

  test('every recorded scenario is here', () {
    expect(scenarios, ['autosave', 'clipboard', 'drag', 'erase', 'highlighter', 'history', 'pages', 'pen',
      'restyle', 'select', 'view']);
  });

  for (final scenario in scenarios) {
    test('$scenario: the controller makes the calls the screen made', () {
      final steps = replay(scenario, Sequence.read(scenario));
      for (final step in steps) {
        expect(step.actual, step.expected, reason: '$scenario step ${step.index} (${step.action})');
      }
    });
  }

  test('the replay covers every recorded step, input, waits and closing included', () {
    var steps = 0;
    for (final scenario in scenarios) {
      final sequence = Sequence.read(scenario);
      expect(replay(scenario, sequence).length, sequence.steps.length, reason: scenario);
      steps += sequence.steps.length;
    }
    expect(steps, 118);
  });

  test('the fake engine refuses calls while a presenter paints', () {
    final engine = FakeEngine();
    final controller = CanvasController(engine);
    engine.painting = true;
    expect(() => controller.undo(), throwsStateError);
    expect(() => controller.selectionCount, throwsStateError);
    engine.painting = false;
    expect(controller.undo(), isFalse);
    expect(engine.log, ['canUndo() -> false']);
  });

  test('restyles merge into one undo step until the next restyle begins', () {
    final engine = FakeEngine();
    final controller = CanvasController(engine, autosave: NotedAutosave(engine.log.add));
    controller.beginRestyle();
    controller.restyleSelection(highlighter: false, color: 1);
    controller.restyleSelection(highlighter: false, widthPx: 2);
    controller.beginRestyle();
    controller.restyleSelection(highlighter: true, color: 3);
    expect(engine.log, [
      'restyleSelection(false, 1, null, false)', 'autosave.edited',
      'restyleSelection(false, null, 2.0, true)', 'autosave.edited',
      'restyleSelection(true, 3, null, false)', 'autosave.edited',
    ]);
  });

  group('autosave in fake time', () {
    late List<String> log;
    late MemoryStore store;
    late CanvasController controller;
    late List<Object> failures;

    void open({bool supported = true, void Function(Object error, StackTrace stack)? onFailure}) {
      log = [];
      failures = [];
      store = MemoryStore()..onSave = () => log.add('save');
      final engine = FakeEngine();
      controller = CanvasController(engine,
          autosave: Autosave(store, supported: supported, onFailure: onFailure ?? (error, _) => failures.add(error)));
    }

    void draw() {
      controller.pointerDown(const PointerSample(pointer: 1, x: 0, y: 0, timeUs: 0));
      controller.edited();
      controller.pointerUp(1, 1000);
      controller.edited();
    }

    test('a save runs one second after the last edit, and each edit restarts the wait', () => fakeAsync((time) {
      open();
      draw();
      expect(controller.unsaved, isTrue);
      time.elapse(const Duration(milliseconds: 999));
      draw();
      time.elapse(const Duration(milliseconds: 999));
      expect(log, isEmpty);
      time.elapse(const Duration(milliseconds: 1));
      expect(log, ['save']);
      expect(controller.unsaved, isFalse);
      time.elapse(const Duration(seconds: 5));
      expect(log, ['save'], reason: 'nothing new to save');
    }));

    test('a flush saves at once and cancels the pending save', () => fakeAsync((time) {
      open();
      draw();
      _settle(time, controller.flush());
      expect(log, ['save']);
      time.elapse(const Duration(seconds: 2));
      expect(log, ['save']);
      _settle(time, controller.flush());
      expect(log, ['save'], reason: 'a flush with nothing edited writes nothing');
    }));

    test('a failed save stays unsaved, reports the error and is retried on the next edit', () => fakeAsync((time) {
      open();
      store.failure = StateError('disk full');
      draw();
      time.elapse(const Duration(seconds: 1));
      expect(log, ['save']);
      expect(failures, hasLength(1));
      expect(controller.unsaved, isTrue);
      time.elapse(const Duration(seconds: 5));
      expect(log, ['save'], reason: 'no retry until the next edit or flush');
      store.failure = null;
      controller.edited();
      time.elapse(const Duration(seconds: 1));
      expect(log, ['save', 'save']);
      expect(store.saved, 1);
      expect(controller.unsaved, isFalse);
    }));

    test('an edit while a save runs goes into one more save', () => fakeAsync((time) {
      open();
      final gate = store.gate = Completer<void>();
      draw();
      time.elapse(const Duration(seconds: 1));
      expect(log, ['save']);
      draw();
      final flushed = controller.flush();
      time.flushMicrotasks();
      expect(log, ['save'], reason: 'the held save is still running');
      gate.complete();
      _settle(time, flushed);
      expect(log, ['save', 'save']);
      expect(store.saved, 2);
      expect(controller.unsaved, isFalse);
    }));

    test('an edit while a save runs is saved once, one delay later', () => fakeAsync((time) {
      for (final held in [const Duration(milliseconds: 100), const Duration(milliseconds: 1500)]) {
        open();
        final gate = store.gate = Completer<void>();
        draw();
        time.elapse(const Duration(seconds: 1));
        draw();
        time.elapse(held);
        gate.complete();
        time.elapse(const Duration(milliseconds: 400));
        expect((log.length, controller.unsaved), (1, true), reason: 'the edit waits after a save of $held');
        time.elapse(const Duration(seconds: 5));
        expect((log.length, store.saved, controller.unsaved), (2, 2, false));
      }
    }));

    test('a pen that keeps moving while a save runs starts no row of saves', () => fakeAsync((time) {
      open();
      final gate = store.gate = Completer<void>();
      draw();
      time.elapse(const Duration(seconds: 1));
      for (var i = 0; i < 250; i++) {
        if (i == 50) gate.complete();
        draw();
        time.elapse(const Duration(milliseconds: 8));
      }
      expect(log, hasLength(1));
      time.elapse(const Duration(seconds: 5));
      expect((log.length, controller.unsaved), (2, false));
    }));

    test('a flush during the wait or during a save ends with everything saved, for every caller', () => fakeAsync((time) {
      open();
      var gate = store.gate = Completer<void>();
      draw();
      time.elapse(const Duration(seconds: 1));
      draw();
      gate.complete();
      time.flushMicrotasks();
      expect((log.length, controller.unsaved), (1, true));
      _settle(time, controller.flush());
      expect((log.length, controller.unsaved), (2, false), reason: 'a flush in the wait saves at once');
      time.elapse(const Duration(seconds: 5));
      expect(log, hasLength(2));

      gate = store.gate = Completer<void>();
      draw();
      final done = <String>[];
      unawaited(controller.flush().then((_) => done.add('first')));
      unawaited(controller.flush().then((_) => done.add('second')));
      time.flushMicrotasks();
      draw();
      expect((log.length, done.length), (3, 0), reason: 'both wait for the save that runs');
      gate.complete();
      time.flushMicrotasks();
      expect((log.length, controller.unsaved, done.length), (4, false, 2));
      time.elapse(const Duration(seconds: 5));
      expect(log, hasLength(4));
    }));

    test('leaving asks while edits stay unsaved: retry, then leave or stay', () => fakeAsync((time) {
      open();
      store.failure = StateError('read-only');
      draw();
      final answers = [UnsavedLeaveAction.retry, null];
      expect(_settle(time, controller.saveBeforeLeaving(() async => answers.removeAt(0), failed: _unexpected)), isFalse);
      expect(log, ['save', 'save'], reason: 'the flush, then the retry');
      expect(_settle(time, controller.saveBeforeLeaving(() async => UnsavedLeaveAction.leave, failed: _unexpected)), isTrue);
      store.failure = null;
      expect(_settle(time, controller.saveBeforeLeaving(() async => fail('nothing is unsaved'), failed: _unexpected)), isTrue);
      expect(controller.unsaved, isFalse);
    }));

    test('a save whose failure report throws still asks: retry, stay, leave', () => fakeAsync((time) {
      open(onFailure: (_, _) => throw StateError('the report failed'));
      store.failure = StateError('read-only');
      draw();
      final reported = <(String, bool)>[];
      void failed(Object error, StackTrace stack, {required bool retry}) => reported.add(('$error', retry));
      final answers = [UnsavedLeaveAction.retry, null];
      expect(_settle(time, controller.saveBeforeLeaving(() async => answers.removeAt(0), failed: failed)), isFalse);
      expect(answers, isEmpty, reason: 'asked after the save and after the retry');
      expect(log, ['save', 'save']);
      expect(reported, [('Bad state: the report failed', false), ('Bad state: the report failed', true)]);
      expect(controller.unsaved, isTrue);
      expect(_settle(time, controller.saveBeforeLeaving(() async => UnsavedLeaveAction.leave, failed: failed)), isTrue);
      expect(_settle(time, controller.saveBeforeLeaving(() async {
        store.failure = null;
        return UnsavedLeaveAction.retry;
      }, failed: failed)), isTrue);
      expect(controller.unsaved, isFalse);
      expect(reported, hasLength(4), reason: 'only the two saves before each answer failed');
    }));

    test('without a place to save, edits never mark the canvas unsaved', () => fakeAsync((time) {
      open(supported: false);
      draw();
      time.elapse(const Duration(seconds: 2));
      _settle(time, controller.flush());
      expect(log, isEmpty);
      expect(controller.unsaved, isFalse);
    }));

    test('a canvas opened without autosave never saves and may always close', () => fakeAsync((time) {
      final controller = CanvasController(FakeEngine());
      controller.edited();
      expect(controller.unsaved, isFalse);
      expect(_settle(time, controller.saveBeforeLeaving(() async => fail('nothing is unsaved'), failed: _unexpected)), isTrue);
    }));
  });

  group('navigation the screen offers', () {
    late FakeEngine engine;
    late CanvasController controller;

    setUp(() {
      engine = FakeEngine();
      controller = CanvasController(engine, autosave: NotedAutosave(engine.log.add));
    });

    test('the zoom gauge zooms to a level and counts it as an edit only when the view moved', () {
      engine.reset(['setZoomLog10(-3.5, true) -> true']);
      expect(controller.zoomTo(-3.5, keepHistory: true), isTrue);
      expect(engine.log, ['setZoomLog10(-3.5, true) -> true', 'autosave.edited']);
      engine.reset();
      expect(controller.zoomTo(2.0, keepHistory: false), isFalse);
      expect(engine.log, ['setZoomLog10(2.0, false) -> false']);
    });

    test('only a successful bookmark save dirties the document once', () {
      engine.reset();
      expect(controller.saveBookmark('A'), isNull);
      expect(engine.log, ['saveBookmark(A)', 'autosave.edited']);
      engine.reset(['saveBookmark(A) -> duplicate']);
      expect(controller.saveBookmark('A'), 'duplicate');
      expect(engine.log, ['saveBookmark(A) -> duplicate']);
    });

    test('a bookmark jump moves the view and counts as an edit', () {
      engine.reset(['jumpToBookmark(2) -> true']);
      expect(controller.jumpToBookmark(2), isTrue);
      expect(engine.log, ['jumpToBookmark(2) -> true', 'autosave.edited']);
      engine.reset();
      expect(controller.jumpToBookmark(9), isFalse);
      expect(engine.log, ['jumpToBookmark(9) -> false']);
    });

    test('a page pill jump keeps the zoom', () {
      engine.reset(['jumpToPage(4, 0) -> true']);
      expect(controller.jumpToPage(4), isTrue);
      expect(engine.log, ['jumpToPage(4, 0) -> true', 'autosave.edited']);
    });

    test('pulling past the last page adds one and goes there at the same zoom', () {
      engine.reset(['addPage(false) -> 3', 'jumpToPage(3, 0) -> true']);
      controller.appendPage();
      expect(engine.log, ['addPage(false) -> 3', 'jumpToPage(3, 0) -> true', 'autosave.edited']);
    });

    test('adding from the pages panel fits the new page, after the active one or after a chosen one', () {
      engine.reset(['addPage(true) -> 2', 'jumpToPage(2, 1) -> true']);
      controller.insertPage(afterActive: true);
      expect(engine.log, ['addPage(true) -> 2', 'jumpToPage(2, 1) -> true', 'autosave.edited']);
      engine.reset(['jumpToPage(0, 0) -> true', 'addPage(true) -> 1', 'jumpToPage(1, 1) -> true']);
      controller.insertPageAfter(0);
      expect(engine.log,
          ['jumpToPage(0, 0) -> true', 'addPage(true) -> 1', 'jumpToPage(1, 1) -> true', 'autosave.edited']);
    });

    test('showing a page outside the canvas does nothing', () {
      expect(controller.showPage(3, pageCount: 3), isFalse);
      expect(controller.showPage(-1, pageCount: 3), isFalse);
      expect(engine.log, isEmpty);
      expect(controller.showPage(2, pageCount: 3, fitMode: 2), isTrue);
      expect(engine.log, ['jumpToPage(2, 2) -> false', 'autosave.edited']);
    });
  });
}

void _unexpected(Object error, StackTrace stack, {required bool retry}) => fail('the save threw $error');

T _settle<T>(FakeAsync time, Future<T> future) {
  late T value;
  Object? error;
  var done = false;
  future.then((v) {
    value = v;
    done = true;
  }, onError: (Object e) {
    error = e;
    done = true;
  });
  time.flushMicrotasks();
  if (!done) fail('the future still waits');
  if (error case final e?) throw e;
  return value;
}
