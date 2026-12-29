import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:isolate';
import 'dart:typed_data' show Uint32List;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart' show InkPoints;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vello_benchmark_metrics.dart' show summarizeMicros;
import 'vello_parity.dart' show picturePixels;

const _early = bool.fromEnvironment('CPU_EARLY_RELEASE');
const _rounds = 20;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  testWidgets('CPU fallback compares paired synthetic pen and selection frames', (tester) async {
    final policy = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
    addTearDown(() => binding.framePolicy = policy);
    final startup = Stopwatch()..start();
    final worker = await _Worker.start();
    startup.stop();
    addTearDown(worker.close);
    final queue = _Latest(worker);
    final timings = <ui.FrameTiming>[];
    binding.addTimingsCallback(timings.addAll);
    addTearDown(() => binding.removeTimingsCallback(timings.addAll));
    final frames = <int, _Frame>{};
    final selection = _Ink(10000);
    var pair = 0;
    var requests = 0;
    var extraFrames = 0;

    Future<void> compare(String phase, _Ink ink, int offset) async {
      pair++;
      final centers = _centers(ink, offset);
      final results = <_Result>[];
      final round = (pair - 1) ~/ 6;
      final asyncFirst = round.isOdd != pair.isEven;
      final paths = asyncFirst ? ['async', 'sync'] : ['sync', 'async'];
      if (_early && phase == 'selection_release') paths.insert(round % 3, 'early');
      for (final path in paths) {
        final input = developer.Timeline.now;
        Future<void> paint(String stage, void Function(Canvas) draw) async {
          final sample = _Frame('$phase/$stage', input, phase == 'selection_release' ? path : null);
          await tester.pumpWidget(CustomPaint(painter: _PaintFrame(sample, draw)));
          expect(sample.numbers, hasLength(1));
          final number = sample.numbers.single;
          expect(number, isNonNegative);
          expect(frames.containsKey(number), isFalse);
          frames[number] = sample;
        }

        if (path == 'early') {
          final release = _Release(queue, ink, offset);
          final dispatch = developer.Timeline.now - input;
          _Result? shown;
          await paint('early_feedback', (canvas) {
            final exact = release.atPaint;
            if (exact == null) {
              _feedback(canvas, centers);
            } else {
              _draw(canvas, exact);
              shown = exact;
            }
          });
          final first = frames.values.last;
          first.dispatchUs = dispatch;
          final result = (await release.done)!;
          if (shown == null) {
            extraFrames++;
            await paint('early_final', (canvas) {
              shown = release.atPaint!;
              _draw(canvas, shown!);
            });
          } else {
            first.alsoFinal = '$phase/early_final';
          }
          expect(shown!.runs, same(result.runs));
          requests++;
          expect(result.generation, requests);
          results.add(result);
        } else if (path == 'async') {
          late Future<_Result?> pending;
          await paint('async_feedback', (canvas) {
            pending = queue.submit(ink, offset);
            _feedback(canvas, centers);
          });
          final result = (await pending)!;
          await paint('async_final', (canvas) {
            if (result.generation != queue.generation) throw StateError('Stale selection');
            _draw(canvas, result);
          });
          requests++;
          expect(result.generation, requests);
          results.add(result);
        } else {
          await paint('sync', (canvas) {
            final result = _raster(ink, offset, pair);
            if (result.generation != pair) throw StateError('Wrong sync generation');
            _draw(canvas, result);
            results.add(result);
          });
        }
        frames.values.last.cpuUs = results.last.cpuUs;
      }
      expect(results, hasLength(paths.length));
      for (final result in results.skip(1)) {
        expect(listEquals(results.first.runs, result.runs), isTrue);
      }
    }

    for (var round = 0; round < _rounds; round++) {
      await compare('cold_pen', _Ink(1), round % 3);
      for (var step = 1; step <= 4; step++) {
        await compare('selection_motion', selection, step * 6);
      }
      await compare('selection_release', selection, 25 + round % 6);
    }
    expect(worker.sent, List.generate(_rounds * (_early ? 7 : 6), (i) => i + 1));
    expect(frames, hasLength(_rounds * (_early ? 19 : 18) + extraFrames));
    if (_early) {
      expect(frames.values.where((f) => f.alsoFinal != null), hasLength(_rounds - extraFrames));
      debugPrintSynchronously('early release first_frame_exact=${_rounds - extraFrames} second_frame=$extraFrames');
    }
    await _report(frames, timings, startup.elapsedMicroseconds);
  });

  testWidgets('CPU raster rejects superseded and cancelled selection results', (tester) async {
    final worker = await _Worker.start();
    addTearDown(worker.close);
    final queue = _Latest(worker);
    final ink = _Ink(10000);
    final first = queue.submit(ink, 1);
    final replaced = queue.submit(ink, 2);
    final latest = queue.submit(ink, 3);
    expect(await replaced, isNull);
    expect(await first, isNull);
    final result = (await latest)!;
    expect(result.generation, 3);
    expect(listEquals(result.runs, _raster(ink, 3, 3).runs), isTrue);
    expect(worker.sent, [1, 3]);

    final active = queue.submit(ink, 4);
    final pending = queue.submit(ink, 5);
    queue.cancel();
    final release = queue.submit(ink, 6);
    expect(await pending, isNull);
    expect(await active, isNull);
    expect((await release)!.generation, 7);
    expect(worker.sent, [1, 3, 4, 7]);

    final abandoned = queue.submit(ink, 7);
    queue.cancel();
    expect(await abandoned, isNull);
    expect(worker.sent, [1, 3, 4, 7, 8]);
  });

  testWidgets('early release draws only the current generation under burst and cancellation', (tester) async {
    final worker = await _Worker.start();
    addTearDown(worker.close);
    final queue = _Latest(worker);
    final ink = _Ink(10000);
    final cancelled = _Release(queue, ink, 25);
    expect(cancelled.atPaint, isNull);
    queue.cancel();
    expect(await cancelled.done, isNull);
    expect(() => cancelled.atPaint, throwsStateError);
    for (final burst in [2, 8, 32, 128]) {
      final before = worker.sent.length;
      final staleUs = queue.discardedCpuUs;
      final start = queue.generation;
      final jobs = List.generate(burst, (i) => _Release(queue, ink, 25 + i % 6));
      expect(jobs.last.atPaint, isNull);
      expect(worker.sent.skip(before), [start + 1]);
      final results = await Future.wait(jobs.map((job) => job.done));
      expect(worker.sent.skip(before), [start + 1, start + burst]);
      expect(results.take(burst - 1), everyElement(isNull));
      for (final job in jobs.take(burst - 1)) {
        expect(() => job.atPaint, throwsStateError);
      }
      final current = jobs.last.atPaint!;
      expect(current.generation, start + burst);
      expect(listEquals(current.runs, _raster(ink, 25 + (burst - 1) % 6, current.generation).runs), isTrue);
      queue.cancel();
      expect(() => jobs.last.atPaint, throwsStateError);
      debugPrintSynchronously('release burst=$burst sent=2 stale=1 replaced=${burst - 2} accepted=1 '
          'discarded_raster_us=${queue.discardedCpuUs - staleUs} accepted_raster_us=${current.cpuUs}');
    }
  }, skip: !_early);

  testWidgets('release feedback covers the same pixels as the final runs at unit scale', (tester) async {
    final ink = _Ink(10000);
    Future<Uint8List> pixels(void Function(Canvas) draw) async {
      final recorder = ui.PictureRecorder();
      draw(Canvas(recorder));
      final bytes = await picturePixels(recorder.endRecording(), const Size(340, 340), 1);
      return Uint8List.sublistView(bytes);
    }
    for (var offset = 25; offset <= 30; offset++) {
      final points = _centers(ink, offset);
      final feedback = await pixels((canvas) => _feedback(canvas, points));
      final exact = await pixels((canvas) => _draw(canvas, _raster(ink, offset, offset)));
      expect(exact.any((byte) => byte != 0), isTrue);
      expect(listEquals(feedback, exact), isTrue, reason: 'release offset $offset');
    }
  }, skip: !_early);
}

const _color = 0xff184980;

Float32List _centers(_Ink ink, int offset) {
  final centers = Float32List(ink.counts.length * 2);
  for (var i = 0; i < ink.counts.length; i++) {
    centers[2 * i] = ink.points[8 * i] + 1 + offset;
    centers[2 * i + 1] = ink.points[8 * i + 1] + 1;
  }
  return centers;
}

void _feedback(Canvas canvas, Float32List centers) {
  canvas.drawRawPoints(ui.PointMode.points, centers, Paint()
    ..color = const Color(_color)
    ..strokeWidth = 2
    ..strokeCap = ui.StrokeCap.square);
}

class _Release {
  _Release(this.queue, _Ink ink, int offset) {
    final pending = queue.submit(ink, offset);
    generation = queue.generation;
    done = pending.then((value) => _ready = value);
  }

  final _Latest queue;
  late final int generation;
  late final Future<_Result?> done;
  _Result? _ready;

  _Result? get atPaint {
    if (generation != queue.generation) throw StateError('Stale release');
    return _ready;
  }
}

class _Ink {
  _Ink(int count) : counts = List.filled(count, 4) {
    for (var i = 0; i < count; i++) {
      final x = 4.0 + i % 100 * 3;
      final y = 4.0 + i ~/ 100 * 3;
      points
        ..add(x, y)
        ..add(x + 2, y)
        ..add(x + 2, y + 2)
        ..add(x, y + 2);
    }
  }

  final points = InkPoints();
  final List<int> counts;
}

typedef _Request = (_Ink, int, int);
typedef _Result = ({int generation, Uint32List runs, int cpuUs});

_Result _raster(_Ink ink, int offset, int generation) {
  final watch = Stopwatch()..start();
  final size = ink.counts.length == 1 ? 12 : 340;
  final tiles = <Uint32List>[];
  ScreenInk.rasterTiles(
    0, 0, size, size, [0, _color, ink.counts.length],
    Float64List.fromList([1, 0, 0, 1, offset.toDouble(), 0]),
    ink.points, ink.counts, const [],
    (runs, x, y) => tiles.add(runs!),
  );
  final runs = tiles.single;
  if (runs.length != ink.counts.length * 8 || runs.first != 4 + offset) {
    throw StateError('Unexpected coverage for generation $generation');
  }
  return (generation: generation, runs: runs, cpuUs: watch.elapsedMicroseconds);
}

Future<void> _serve(SendPort replies) async {
  await RustLib.init();
  final requests = ReceivePort();
  replies.send(requests.sendPort);
  await for (final message in requests) {
    final (ink, offset, generation) = message as _Request;
    replies.send(_raster(ink, offset, generation));
  }
}

class _Worker {
  _Worker(this.isolate, this.replies);

  final Isolate isolate;
  final StreamIterator<dynamic> replies;
  late final SendPort requests;
  final sent = <int>[];

  static Future<_Worker> start() async {
    final port = ReceivePort();
    final isolate = await Isolate.spawn(_serve, port.sendPort, onError: port.sendPort, onExit: port.sendPort);
    final worker = _Worker(isolate, StreamIterator<dynamic>(port));
    try {
      worker.requests = await worker._read<SendPort>();
      return worker;
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  Future<T> _read<T>() async {
    if (await replies.moveNext().timeout(const Duration(seconds: 20))) {
      final message = replies.current;
      if (message is T) return message;
      throw StateError('Unexpected raster worker reply: $message');
    }
    throw StateError('Raster worker closed');
  }

  Future<_Result> run(_Request request) async {
    sent.add(request.$3);
    requests.send(request);
    final result = await _read<_Result>();
    if (result.generation != request.$3) throw StateError('Out of order raster result');
    return result;
  }

  Future<void> close() async {
    isolate.kill(priority: Isolate.immediate);
    await replies.cancel();
  }
}

typedef _Job = ({_Request request, Completer<_Result?> done});

class _Latest {
  _Latest(this.worker);

  final _Worker worker;
  int generation = 0;
  int discardedCpuUs = 0;
  bool _busy = false;
  _Job? _pending;

  Future<_Result?> submit(_Ink ink, int offset) {
    final job = (request: (ink, offset, ++generation), done: Completer<_Result?>());
    if (_busy) {
      _pending?.done.complete(null);
      _pending = job;
    } else {
      unawaited(_start(job));
    }
    return job.done.future;
  }

  void cancel() {
    generation++;
    _pending?.done.complete(null);
    _pending = null;
  }

  Future<void> _start(_Job job) async {
    _busy = true;
    try {
      final result = await worker.run(job.request);
      if (result.generation != generation) discardedCpuUs += result.cpuUs;
      job.done.complete(result.generation == generation ? result : null);
    } catch (error, stack) {
      job.done.completeError(error, stack);
    } finally {
      _busy = false;
      final next = _pending;
      _pending = null;
      if (next != null) unawaited(_start(next));
    }
  }
}

void _draw(Canvas canvas, _Result result) {
  ScreenInk.drawRuns(canvas, result.runs, 0, 0, ui.BlendMode.srcOver, 1);
}

class _Frame {
  _Frame(this.stage, this.input, this.releasePath);

  final String stage;
  final int input;
  final String? releasePath;
  final numbers = <int>[];
  int? cpuUs;
  int? dispatchUs;
  String? alsoFinal;
}

class _PaintFrame extends CustomPainter {
  _PaintFrame(this.sample, this.draw);

  final _Frame sample;
  final void Function(Canvas) draw;

  @override
  void paint(Canvas canvas, Size size) {
    sample.numbers.add(ui.PlatformDispatcher.instance.frameData.frameNumber);
    draw(canvas);
  }

  @override
  bool shouldRepaint(_PaintFrame oldDelegate) => true;
}

Future<void> _report(Map<int, _Frame> frames, List<ui.FrameTiming> timings, int startupUs) async {
  final measured = <int, ui.FrameTiming>{};
  var cursor = 0;
  final wait = Stopwatch()..start();
  while (measured.length < frames.length && wait.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    while (cursor < timings.length) {
      final timing = timings[cursor++];
      final number = timing.frameNumber;
      if (!frames.containsKey(number)) continue;
      expect(measured.containsKey(number), isFalse, reason: 'Duplicate engine frame $number');
      measured[number] = timing;
    }
  }
  expect(frames.keys.toSet().difference(measured.keys.toSet()), isEmpty, reason: 'Missing engine frames');
  final groups = <String, Map<String, List<int>>>{};
  final releaseWork = <String, Map<int, ({int ui, int raster})>>{};
  for (final entry in frames.entries) {
    final sample = entry.value;
    expect(sample.numbers, [entry.key]);
    final timing = measured[entry.key]!;
    final finish = timing.timestampInMicroseconds(ui.FramePhase.rasterFinish);
    expect(finish, greaterThanOrEqualTo(sample.input));
    if (sample.releasePath case final path? when _early) {
      final inputs = releaseWork.putIfAbsent(path, () => {});
      final prior = inputs[sample.input] ?? (ui: 0, raster: 0);
      inputs[sample.input] = (
        ui: prior.ui + timing.buildDuration.inMicroseconds + (sample.dispatchUs ?? 0),
        raster: prior.raster + timing.rasterDuration.inMicroseconds,
      );
    }
    for (final stage in [sample.stage, ?sample.alsoFinal]) {
      final metrics = groups.putIfAbsent(stage, () => {});
      void add(String name, int value) => metrics.putIfAbsent(name, () => []).add(value);
      add('engine_ui', timing.buildDuration.inMicroseconds);
      add('engine_raster', timing.rasterDuration.inMicroseconds);
      add('input_to_raster_finish', finish - sample.input);
      if (stage == sample.stage && sample.dispatchUs != null) add('pre_frame_dispatch', sample.dispatchUs!);
      if (stage == (sample.alsoFinal ?? sample.stage) && sample.cpuUs != null) {
        add('cpu_raster_stopwatch', sample.cpuUs!);
      }
    }
  }
  debugPrintSynchronously('CPU raster synthetic fresh pen and 10000 selection contours '
      'worker_start_us=$startupUs mode=${kReleaseMode ? "release" : kProfileMode ? "profile" : "debug"} '
      'presentation_proxy=rasterFinish release=new_offset_without_pointer_up_or_document_commit '
      'early=$_early shared_feedback_and_final_frames=${frames.values.where((f) => f.alsoFinal != null).length}');
  if (_early) {
    expect(releaseWork.keys, unorderedEquals(['sync', 'async', 'early']));
    for (final role in ['early_feedback', 'early_final']) {
      expect(groups['selection_release/$role']?['input_to_raster_finish'], hasLength(_rounds));
    }
  }
  for (final entry in releaseWork.entries) {
    final inputs = entry.value.values;
    expect(inputs, hasLength(_rounds));
    debugPrintSynchronously(jsonEncode({
      'release_work': entry.key,
      'ui_all_frames_plus_dispatch': summarizeMicros(inputs.map((v) => v.ui).toList()),
      'raster_all_frames': summarizeMicros(inputs.map((v) => v.raster).toList()),
    }));
  }
  for (final entry in groups.entries) {
    debugPrintSynchronously(jsonEncode({
      'stage': entry.key,
      for (final metric in entry.value.entries) metric.key: summarizeMicros(metric.value),
    }));
  }
}
