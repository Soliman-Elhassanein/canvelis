import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart' show WorkOrder;
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut, PaperPattern, PaperSpecOut, SelectionOut, SpaceKind, Stretch;
import 'package:canvelis/src/rust/scene.dart' show StyleRun, Transform, VisibleTile;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../support/render_frames.dart' show infinite, page, paged, selected, spread, square, styled, tile, triangles, wide;

class _Surface implements VelloSurface {
  _Surface(this.width, this.height, this.color);

  @override
  final int width;
  @override
  final int height;
  final int color;
  @override
  bool get gpu => false;
  bool disposed = false;

  @override
  void draw(ui.Canvas canvas, ui.Rect source, ui.Rect destination, {ui.BlendMode blend = ui.BlendMode.srcOver}) {
    expect(disposed, isFalse, reason: 'a disposed raster was drawn');
    canvas.drawRect(destination, ui.Paint()..color = ui.Color(color));
  }

  @override
  void dispose() {
    expect(disposed, isFalse, reason: 'a raster was disposed twice');
    disposed = true;
  }
}

class _Fake implements VelloRasterizer {
  _Fake({this.hold = false});

  final bool hold;
  final calls = <(VelloRequest, Completer<VelloResult?>)>[];
  final surfaces = <_Surface>[];

  @override
  Future<VelloResult?> raster(VelloRequest request) {
    final done = Completer<VelloResult?>();
    calls.add((request, done));
    if (!hold) done.complete(_result(request));
    return done.future;
  }

  void finish(int call) => calls[call].$2.complete(_result(calls[call].$1));

  int get pendingBytes {
    var bytes = 0;
    for (final (request, done) in calls) {
      if (done.isCompleted) continue;
      final (_, _, width, height) = _bounds(request);
      bytes += width * height * 4;
    }
    return bytes;
  }

  (double, double, int, int) _bounds(VelloRequest r) {
    var (l, t, right, bottom) = (double.infinity, double.infinity, -double.infinity, -double.infinity);
    for (var i = 0; i < r.points.length; i += 2) {
      final (x, y) = (r.points[i] * r.scale, r.points[i + 1] * r.scale);
      l = l < x.floorToDouble() - 1 ? l : x.floorToDouble() - 1;
      t = t < y.floorToDouble() - 1 ? t : y.floorToDouble() - 1;
      right = right > x.ceilToDouble() + 1 ? right : x.ceilToDouble() + 1;
      bottom = bottom > y.ceilToDouble() + 1 ? bottom : y.ceilToDouble() + 1;
    }
    return (l, t, (right - l).toInt(), (bottom - t).toInt());
  }

  VelloResult _result(VelloRequest r) {
    final (l, t, width, height) = _bounds(r);
    final surface = _Surface(width, height, r.color);
    surfaces.add(surface);
    return VelloResult(surface, l, t);
  }
}

class _Unseen implements PictureHolder {
  _Unseen(this.bytes);

  @override
  int bytes;

  @override
  void letGo(Kept rank, int bytes) {
    if (rank == Kept.spare) this.bytes -= bytes < this.bytes ? bytes : this.bytes;
  }
}

class _CommittedOnlyRasterizer extends _Fake {
  @override
  Future<VelloResult?> raster(VelloRequest request) =>
      request.points.any((point) => point > 100) ? Future.value(null) : super.raster(request);
}

class _Order extends WorkOrder {
  var starts = 0;

  @override
  void start() {
    if (++starts > 20000) throw StateError('work never rests');
    super.start();
  }
}

class _CountedFrames extends Frames {
  final _order = _Order();

  @override
  WorkOrder get work => _order;
}

class _DelayedCompositor implements VelloCompositor {
  final releases = <Completer<void>>[];
  final bridge = const BridgeCompositor(preferGpu: false);

  @override
  Future<Composed?> compose(VelloScene scene) async {
    final release = Completer<void>();
    releases.add(release);
    await release.future;
    return bridge.compose(scene);
  }

  @override
  Future<bool> put(int id, ui.Image image) => bridge.put(id, image);

  @override
  void drop(int id) => bridge.drop(id);

  @override
  Future<void> trim() => bridge.trim();
}

class _FailOnceCompositor implements VelloCompositor {
  final bridge = const BridgeCompositor(preferGpu: false);
  var attempts = 0;

  @override
  Future<Composed?> compose(VelloScene scene) async {
    attempts++;
    if (attempts == 1) return null;
    return bridge.compose(scene);
  }

  @override
  Future<bool> put(int id, ui.Image image) => bridge.put(id, image);

  @override
  void drop(int id) => bridge.drop(id);

  @override
  Future<void> trim() => bridge.trim();
}

class _RetryDelayedCompositor implements VelloCompositor {
  final bridge = const BridgeCompositor(preferGpu: false);
  final releases = <Completer<void>>[];
  var attempts = 0;

  @override
  Future<Composed?> compose(VelloScene scene) async {
    attempts++;
    if (attempts == 1) return null;
    final release = Completer<void>();
    releases.add(release);
    await release.future;
    return bridge.compose(scene);
  }

  @override
  Future<bool> put(int id, ui.Image image) => bridge.put(id, image);

  @override
  void drop(int id) => bridge.drop(id);

  @override
  Future<void> trim() => bridge.trim();
}

class _AlwaysFailCompositor implements VelloCompositor {
  var attempts = 0;

  @override
  Future<Composed?> compose(VelloScene scene) async {
    attempts++;
    return null;
  }

  @override
  Future<bool> put(int id, ui.Image image) async => true;

  @override
  void drop(int id) {}

  @override
  Future<void> trim() async {}
}

Future<void> _until(bool Function() done, {Duration timeout = const Duration(seconds: 15)}) async {
  final end = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle() async {
  await Future<void>.delayed(const Duration(milliseconds: 30));
  await pumpEventQueue();
}

Future<int> _pixel(FlutterPresenter presenter, FrameOut frame, int x, int y, {double ratio = 1}) async {
  final size = presenter.viewport;
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio, selectionChrome: false);
  final picture = recorder.endRecording();
  final image = await picture.toImage((size.width * ratio).ceil(), (size.height * ratio).ceil());
  final bytes = (await image.toByteData())!;
  final width = image.width;
  image.dispose();
  picture.dispose();
  return bytes.getUint32(((y * ratio).round() * width + (x * ratio).round()) * 4);
}

void _paint(FlutterPresenter presenter, FrameOut frame, {double? ratio = 1}) {
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder), frame, pixelRatio: ratio);
  recorder.endRecording().dispose();
}

const _red = 0xc62828ff;
const _white = 0xffffffff;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  for (final zoom in [0.45158, 1.0]) {
    test('CPU committed ink preserves shared pen batches and changed coverage at ${zoom}x', () async {
      final cold = _Fake(hold: true);
      final fresh = _Fake(hold: true);
      FlutterPresenter make(_Fake raster, bool reuse) => FlutterPresenter(
        vello: VelloTiles(Frames(), preferGpu: false, rasterizer: raster, maxActive: 16),
        reuseCpuInk: reuse,
        onRetainedAcks: (_) {},
      )..viewport = const ui.Size.square(96);
      final actual = make(cold, true);
      final reference = make(fresh, false);
      final pair = [actual, reference];
      addTearDown(() {
        for (final presenter in pair) {
          presenter.dispose();
        }
      });
      Future<Uint8List> pixels(FlutterPresenter presenter, FrameOut frame) async {
        presenter.update(frame);
        final recorder = ui.PictureRecorder();
        final ratio = presenter.pixelRatio;
        presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio);
        final picture = recorder.endRecording();
        try {
          expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
          final image = await picture.toImage((96 * ratio).ceil(), (96 * ratio).ceil());
          try {
            return Uint8List.sublistView((await image.toByteData())!);
          } finally {
            image.dispose();
          }
        } finally {
          picture.dispose();
        }
      }

      Uint8List? previous;
      Future<void> check(FrameOut frame, {bool hit = false, bool changed = false}) async {
        final before = actual.cpuInkStats.replays;
        final shown = await pixels(actual, frame);
        expect(shown, await pixels(reference, frame));
        if (changed) expect(shown, isNot(equals(previous)));
        previous = shown;
        expect(actual.cpuInkStats.replays - before, hit ? 1 : 0);
        expect(reference.cpuInkStats.replays, 0);
        expect(reference.cpuInkStats.recordings, 0);
      }

      final source = tile(5, mesh: square(6.125, 3, 52.25, 24), scale: zoom);
      FrameOut scene({bool first = false, double? pen, double shift = 0.25, bool edit = false, bool release = false}) => infinite([
        tile(1, mesh: first || edit ? square(4, 5, edit ? 18 : 42, 55 / zoom) : null, scale: zoom),
        VisibleTile(id: source.id, contentGeneration: BigInt.one, bounds: source.bounds, transform: source.transform,
            changedMesh: first ? source.changedMesh : null, changedStyles: first ? source.changedStyles : null),
        VisibleTile(id: BigInt.from(6), contentGeneration: BigInt.two, bounds: source.bounds,
            clonedFrom: first ? source.id : null, transform: Transform(scale: zoom, translateX: shift, translateY: 0.25)),
        tile(2, mesh: first ? square(9, 8, 40, 40) : null, scale: zoom),
        tile(3, mesh: first ? square(10, 12, 43, 43) : null, scale: zoom),
        tile(4, mesh: release ? square(7.25, 8.5, 37.5, 26.75) : first ? square(18.5, 5, 23, 25) : null),
      ], view: 1, live: pen == null ? null : square(7.25, 8.5, pen, 26.75));

      await check(scene(first: true));
      expect(actual.debugClonedReused, 1);
      expect(actual.cpuInkStats.recordings, 1);
      await check(scene(), hit: true);
      final accepted = actual.cpuInkStats;
      expect(accepted.recordAttempts, 1);
      expect(accepted.replayAttempts, 1);
      expect(accepted.recordAttemptUs, accepted.recordUs);
      expect(accepted.submitAttemptUs, accepted.submitUs);
      await check(scene(pen: 24.5), changed: true);
      expect(actual.cpuInkStats.recordings, 1);
      Future<void> finish(int color) async {
        for (final raster in [cold, fresh]) {
          final i = raster.calls.indexWhere((call) => call.$1.color == color && !call.$2.isCompleted);
          expect(i, greaterThanOrEqualTo(0));
          raster.finish(i);
        }
        await pumpEventQueue();
      }

      await finish(0xff2e7d32);
      await check(scene(pen: 28.25));
      await check(scene(pen: 31.5), hit: true);
      for (final presenter in pair) {
        final tiles = presenter.vello!;
        expect(tiles.ready, 1);
        expect(tiles.debugCpuDraws, greaterThan(0));
        tiles.letGo(Kept.shown, tiles.bytes);
      }
      await finish(0xff6a1b9a);
      await check(scene(pen: 32.25));
      expect(actual.vello!.ready, 1);
      await check(scene(pen: 34.25), hit: true);
      final editX = (30 * zoom).floor();
      int editPixel() => ByteData.sublistView(previous!).getUint32((49 * 96 + editX) * 4);
      expect(editPixel(), _red, reason: 'visible ink before edit at ($editX, 49) at ${zoom}x');
      await check(scene(edit: true, pen: 34.25), changed: true);
      expect(editPixel(), _white, reason: 'exposed paper after edit at ($editX, 49) at ${zoom}x');
      await finish(0xffc62828);
      expect(actual.vello!.debugStale, greaterThan(0));
      await check(scene(pen: 37.5), hit: true);
      await check(scene(release: true), hit: true, changed: true);
      await check(scene(), hit: true);
      await check(scene(shift: 1.75), changed: true);
      await check(scene(shift: 0.75), changed: true);
      await check(scene(shift: 0.75), hit: true);
      actual.embeds.memory.relieve(hidden: false);
      await check(scene(shift: 0.75));
      actual.invalidateScreen();
      await check(scene(shift: 0.75));
      for (final presenter in pair) {
        presenter.viewport = const ui.Size(80, 92);
      }
      await check(scene(shift: 0.75));
      await check(scene(shift: 0.75), hit: true);
      actual.screenUpload.releaseHeld();
      expect(actual.embeds.memory.used, greaterThan(actual.vello!.bytes));
      void expectOnlyPending(FlutterPresenter presenter, _Fake raster) {
        final pending = raster.pendingBytes;
        expect(pending, greaterThan(0));
        expect(presenter.embeds.memory.used, pending);
      }

      final presenters = [(actual, cold), (reference, fresh)];
      for (final (presenter, raster) in presenters) {
        presenter.embeds.memory.relieve(hidden: true);
        expectOnlyPending(presenter, raster);
        presenter.embeds.memory.resume();
      }
      for (final ratio in [1.25, 1.5, 2.75]) {
        for (final presenter in pair) {
          presenter.pixelRatio = ratio;
        }
        await check(scene(shift: 0));
        for (final fraction in [0.25, 0.5, 0.75]) {
          await check(scene(shift: fraction / ratio));
          await check(scene(shift: fraction / ratio), hit: true);
        }
      }
      for (final presenter in pair) {
        presenter.dispose();
      }
      pair.clear();
      for (final (presenter, raster) in presenters) {
        expectOnlyPending(presenter, raster);
        for (final (i, call) in raster.calls.indexed) {
          if (!call.$2.isCompleted) raster.finish(i);
        }
        await pumpEventQueue();
        expect(presenter.embeds.memory.used, 0);
        expect(raster.surfaces.every((surface) => surface.disposed), isTrue);
      }
    });
  }
  test('CPU committed ink discards prefix credit when the live suffix exceeds the budget', () async {
    final raster = _Fake(hold: true);
    final cache = VelloTiles(Frames(), rasterizer: raster, preferGpu: false);
    final presenter = FlutterPresenter(vello: cache, reuseCpuInk: true)..viewport = wide;
    addTearDown(presenter.dispose);
    final warm = infinite([
      tile(1, mesh: square(4, 4, 20, 20)),
      tile(2, mesh: square(24, 4, 40, 20)),
    ]);
    presenter.update(warm);
    await _until(() => raster.calls.length == 2);
    raster.finish(raster.calls.indexWhere((call) => call.$1.color == 0xff2e7d32));
    await _until(() => cache.ready == 1);
    expect(cache.canPaint(warm.tiles.first, 1), isFalse);
    expect(cache.canPaint(warm.tiles.last, 1), isTrue);
    _paint(presenter, warm);
    expect(presenter.cpuInkStats.recordings, 1);
    final large = infinite([
      tile(1),
      tile(2),
      tile(3, mesh: square(0, 0, 1920, 1200)),
    ], live: square(80, 80, 120, 120));
    presenter.update(large);
    expect(cache.ready, 1);
    final draws = cache.debugCpuDraws;
    expect(await _pixel(presenter, large, 100, 100), 0x00897bff);
    expect(cache.debugCpuDraws - draws, 2, reason: 'the sharp and rough passes both drew the separator');
    expect(presenter.screenFrame, same(large));
    final discarded = presenter.cpuInkStats;
    expect(discarded.replays, 0);
    expect(discarded.replayAttempts, 1);
    expect(discarded.submitUs, 0);
    expect(discarded.recordings, 1);
    _paint(presenter, large);
    final retry = presenter.cpuInkStats;
    expect(retry.recordAttempts, 2);
    expect(retry.replayAttempts, 1);
    expect(retry.recordings, 1);
    expect(retry.recordUs, discarded.recordUs);
    expect(retry.replays, 0);
  });

  test('CPU committed ink excludes empty and unadmitted recordings', () async {
    final cache = VelloTiles(Frames(), preferGpu: false, memory: PictureMemory(limit: 0));
    final presenter = FlutterPresenter(vello: cache, reuseCpuInk: true)..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final empty = infinite([tile(1, mesh: emptyMesh())]);
    presenter.update(empty);
    expect(await _pixel(presenter, empty, 10, 10), _white);
    expect(presenter.cpuInkStats.recordAttempts, 1);
    expect(presenter.cpuInkStats.recordings, 0);
    final visible = infinite([tile(1, mesh: square(2, 2, 20, 20))]);
    presenter.update(visible);
    expect(await _pixel(presenter, visible, 10, 10), _red);
    _paint(presenter, visible);
    final stats = presenter.cpuInkStats;
    expect(stats.recordAttempts, 3);
    expect(stats.recordings, 0);
    expect(stats.recordUs, 0);
    expect(stats.replayAttempts, 0);
    expect(stats.replays, 0);
  });

  test('rough ink with a cache hit between two misses', () async {
    final cache = VelloTiles(Frames(), rasterizer: _CommittedOnlyRasterizer());
    final presenter = FlutterPresenter(vello: cache)..viewport = wide;
    addTearDown(presenter.dispose);
    final frame = infinite([
      tile(2, mesh: square(0, 0, 1920, 1200)),
      tile(5, mesh: square(0, 0, 30, 30)),
      tile(1, mesh: square(0, 0, 1920, 1200)),
    ]);
    presenter.update(frame);
    await _until(() => cache.ready == 1);
    expect(await _pixel(presenter, frame, 10, 10), _red);
  });

  for (final (size, ratio) in const [(ui.Size(375, 667), 3.0), (ui.Size(768, 1024), 2.0), (wide, 1.0)]) {
    for (final cachedFirst in [true, false]) {
      test('rough ink respects overlap at $size with cached first $cachedFirst', () async {
        final cache = VelloTiles(Frames(), rasterizer: _CommittedOnlyRasterizer());
        final presenter = FlutterPresenter(vello: cache)
          ..viewport = size
          ..pixelRatio = ratio;
        addTearDown(presenter.dispose);
        final cached = tile(5, mesh: square(0, 0, 30, 30));
        final miss = tile(1, mesh: square(0, 0, size.width, size.height));
        final frame = infinite(cachedFirst ? [cached, miss] : [miss, cached]);
        presenter.update(frame);
        await _until(() => cache.ready == 1);
        expect(await _pixel(presenter, frame, 10, 10, ratio: ratio), cachedFirst ? _red : 0x0277bdff);
        expect(cache.debugDraws, cachedFirst ? 2 : 1, reason: 'only a leading hit also draws before the sharp attempt fails');
      });
    }
  }

  test('rough ink keeps a blended mark over a pen', () async {
    final presenter = FlutterPresenter()..viewport = wide;
    addTearDown(presenter.dispose);
    final frame = infinite([
      tile(1, mesh: square(0, 0, 1920, 1200)),
      tile(5, mesh: square(0, 0, 30, 30), highlighter: true),
    ]);
    presenter.update(frame);
    expect(await _pixel(presenter, frame, 10, 10), 0x952828ff);
  });

  test('rough ink budget failure keeps the last complete picture', () async {
    final presenter = FlutterPresenter()..viewport = wide;
    addTearDown(presenter.dispose);
    final good = infinite([tile(1, mesh: square(0, 0, 30, 30))]);
    presenter.update(good);
    expect(await _pixel(presenter, good, 10, 10), _red);
    final missing = infinite([tile(5, mesh: square(0, 0, 30, 30))],
        selection: selected(bounds: [0, 0, 40, 40], pivot: [20, 20]));
    presenter.update(missing);
    expect(await _pixel(presenter, missing, 10, 10), _red);
    expect(presenter.screenFrame, same(good));
  });

  test('finished tiles ask for no frame on a sharp still canvas and refill past 256', () async {
    final frames = Frames();
    final fake = _Fake(hold: true);
    final cache = VelloTiles(frames, rasterizer: fake, maxActive: 1);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(1280, 720);
    addTearDown(presenter.dispose);
    const count = 257;
    final frame = infinite([
      for (var i = 1; i <= count; i++) tile(i, mesh: square(0, 0, 2, 2), x: (i % 100) * 3.0, y: (i ~/ 100) * 3.0),
    ]);
    presenter.update(frame);
    _paint(presenter, frame);
    await pumpEventQueue(times: 1);
    for (var i = 0; i < count; i++) {
      expect(frames.asked, isEmpty);
      fake.finish(i);
      await pumpEventQueue(times: 1);
    }
    expect(cache.ready, count);
    expect(frames.asked, isEmpty);
  });

  test('finished tiles ask for one frame once rough ink can turn sharp', () async {
    final frames = Frames();
    final fake = _Fake(hold: true);
    final cache = VelloTiles(frames, rasterizer: fake, maxActive: 1);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(1280, 720);
    addTearDown(presenter.dispose);
    final frame = infinite([
      tile(1, mesh: square(0, 0, 1000, 720)),
      tile(2, mesh: square(0, 0, 1000, 720), highlighter: true),
      tile(3, mesh: square(0, 0, 1000, 720)),
    ]);
    presenter.update(frame);
    _paint(presenter, frame);
    await pumpEventQueue(times: 1);
    for (var i = 0; i < 2; i++) {
      fake.finish(i);
      await pumpEventQueue(times: 1);
      expect(frames.asked, isEmpty);
    }
    fake.finish(2);
    await pumpEventQueue(times: 1);
    expect(frames.asked, hasLength(1));
    final draws = cache.debugDraws;
    _paint(presenter, frame);
    expect(cache.debugDraws - draws, 3);
  });

  test('finished tiles ask for one frame once old page ink can update', () async {
    final frames = Frames();
    final fake = _Fake(hold: true);
    final cache = VelloTiles(frames, rasterizer: fake, maxActive: 1);
    final presenter = FlutterPresenter(vello: cache, screenUpload: ScreenUpload(_DelayedCompositor()))
      ..viewport = const ui.Size(1280, 720);
    addTearDown(presenter.dispose);
    final frame1 = paged([page(1, [0, 0, 1000, 700], [tile(1, mesh: square(10, 10, 20, 20))])]);
    presenter.update(frame1);
    _paint(presenter, frame1);
    await pumpEventQueue(times: 1);
    fake.finish(0);
    await pumpEventQueue(times: 1);
    expect(frames.asked, isEmpty);
    expect(presenter.screenFrame, same(frame1));

    final frame2 = paged([
      page(1, [0, 0, 1000, 700], [
        tile(2, mesh: square(0, 0, 900, 700)),
        tile(3, mesh: square(0, 0, 900, 700), highlighter: true),
        tile(4, mesh: square(0, 0, 900, 700)),
        tile(5, mesh: square(0, 0, 900, 700), highlighter: true),
      ]),
    ]);
    presenter.update(frame2);
    _paint(presenter, frame2);
    await pumpEventQueue(times: 1);
    expect(presenter.screenFrame, same(frame1));
    for (var i = 1; i < 4; i++) {
      fake.finish(i);
      await pumpEventQueue(times: 1);
      expect(frames.asked, isEmpty);
    }
    fake.finish(4);
    await pumpEventQueue(times: 1);
    expect(frames.asked, hasLength(1));
    _paint(presenter, frame2);
    expect(presenter.screenFrame, same(frame2));
  });

  test('finished tiles ask for one frame once stretched ink has its preview', () async {
    final frames = Frames();
    final fake = _Fake(hold: true);
    final cache = VelloTiles(frames, rasterizer: fake, maxActive: 1, settleDelay: const Duration(seconds: 5));
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(1280, 720);
    addTearDown(presenter.dispose);
    final frame = infinite([
      tile(1, mesh: square(0, 0, 10, 10)),
      tile(2, mesh: square(0, 0, 10, 10), x: 20),
    ]);
    presenter.update(frame);
    _paint(presenter, frame);
    await pumpEventQueue(times: 1);
    fake.finish(0);
    await pumpEventQueue(times: 1);
    fake.finish(1);
    await pumpEventQueue(times: 1);
    expect(frames.asked, isEmpty);

    final zoomed = infinite([
      tile(1, scale: 3.5),
      tile(2, x: 20, scale: 3.5),
    ]);
    presenter.update(zoomed);
    _paint(presenter, zoomed);
    await pumpEventQueue(times: 1);
    fake.finish(2);
    await pumpEventQueue(times: 1);
    expect(frames.asked, isEmpty);
    fake.finish(3);
    await pumpEventQueue(times: 1);
    expect(frames.asked, hasLength(1));
  });

  for (final (size, active) in const [(ui.Size(375, 667), 4), (ui.Size(768, 1024), 5), (ui.Size(1440, 900), 5)]) {
    test('dragged highlighter uses page 5 paper with page ${active + 1} active at $size', () async {
      final presenter = FlutterPresenter(
        vello: VelloTiles(Frames(), rasterizer: _Fake(hold: true)),
        screenUpload: ScreenUpload(_DelayedCompositor()),
      )..viewport = size;
      addTearDown(presenter.dispose);
      const dark = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xff1c1c1e, basePattern: PaperPattern.blank,
          spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xff000000, imageCoverFit: true);
      final mesh = square(0, 0, 20, 20);
      final reference = tile(1, mesh: mesh, x: 40, y: 40, highlighter: true);
      final frame = FrameOut(
        pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [], activeMesh: triangles([]),
        spaceKind: SpaceKind.pages, activePageIndex: active, pageCount: 6,
        pages: [
          page(5, [0, 0, 300, 300], [reference], paper: dark),
          page(6, [0, 320, 300, 620], []),
        ],
        selection: SelectionOut(
          hasEmbed: false, hasInk: true, outline: Float32List(0), bounds: Float32List.fromList([80, 40, 100, 60]),
          mesh: mesh, styles: reference.changedStyles, pivot: Float32List.fromList([80, 40]),
          scale: 1, angle: 0, moved: Float32List(2), paperColor: dark.paperColor,
        ),
      );
      presenter.update(frame);
      final committed = await _pixel(presenter, frame, 50, 50);
      expect(committed, isNot(await _pixel(presenter, frame, 70, 50)));
      expect(await _pixel(presenter, frame, 90, 50), committed);
    });
  }

  test('live ink remains visible when the full CPU raster exceeds its pixel budget', () async {
    final cache = VelloTiles(Frames(), rasterizer: _CommittedOnlyRasterizer());
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(1280, 720);
    addTearDown(presenter.dispose);
    final frame = infinite([tile(1, mesh: square(5, 5, 15, 15))], live: square(0, 0, 1280, 720));
    presenter.update(frame);
    await _until(() => cache.ready == 1);
    expect(await _pixel(presenter, frame, 100, 100, ratio: 2), 0x00897bff);
    expect(await _pixel(presenter, frame, 1270, 710, ratio: 2), 0x00897bff);
    expect(presenter.screenFrame, same(frame));
    expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);

    final released = infinite([
      tile(1),
      tile(2, mesh: square(0, 0, 1280, 720)),
    ]);
    presenter.update(released);
    expect(await _pixel(presenter, released, 100, 100, ratio: 2), 0x2e7d32ff);
    expect(await _pixel(presenter, released, 1270, 710, ratio: 2), 0x2e7d32ff);
    expect(presenter.screenFrame, same(released));
    expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
  });

  for (final x in [4.0, 2.0, 0.5, -1.0]) {
    test('ink stretched by $x keeps its shape on release without the direct texture', () async {
      final presenter = FlutterPresenter(
        vello: VelloTiles(Frames(), rasterizer: _Fake(hold: true)),
        screenUpload: ScreenUpload(_DelayedCompositor()),
      )..viewport = const ui.Size(200, 100);
      addTearDown(presenter.dispose);
      final left = x < 0 ? 20 * x : 0.0;
      final right = x < 0 ? 0.0 : 20 * x;
      final held = infinite([], selection: selected(mesh: square(left, 0, right, 20),
          bounds: [40 + left, 40, 40 + right, 60], pivot: [40, 40], stretch: Stretch(drag: 1, x: x, y: 1)));
      final released = infinite([tile(1, mesh: square(40 + left, 40, 40 + right, 60))]);
      for (final frame in [held, released]) {
        presenter.update(frame);
        for (final px in [39 + left, 41 + left, 39 + right, 41 + right]) {
          expect(await _pixel(presenter, frame, px.toInt(), 50), px > 40 + left && px < 40 + right ? isNot(_white) : _white);
        }
        expect(await _pixel(presenter, frame, 50, 80), _white);
      }
    });
  }

  final tooMuch = [
    tile(1, mesh: spread(10, 10, right: 1900, bottom: 1100)),
    tile(2, mesh: spread(10, 40, right: 1900, bottom: 1070), highlighter: true),
    tile(3, mesh: spread(10, 70, right: 1900, bottom: 1040)),
  ];
  for (final (name, frame) in [
    ('an infinite canvas', infinite(tooMuch)),
    ('pages', paged([page(1, [0, 0, 1950, 1150], tooMuch)])),
    ('an infinite canvas with ink in hand', infinite([
      tooMuch.first,
    ], selection: selected(mesh: spread(10, 40, right: 1900, bottom: 1070), bounds: [10, 40, 1900, 1070], pivot: [0, 0]))),
  ]) {
    test('$name on a screen too large to draw sharp at once shows its first frame without the direct texture', () async {
      final presenter = FlutterPresenter(
        vello: VelloTiles(Frames(), rasterizer: _Fake(hold: true)),
        screenUpload: ScreenUpload(_DelayedCompositor()),
      )..viewport = wide;
      addTearDown(presenter.dispose);
      presenter.update(frame);
      expect(await _pixel(presenter, frame, 1000, 600), _white);
      for (final (x, y) in [(15, 15), (15, 45), (1895, 1095), (1895, 1065)]) {
        expect(await _pixel(presenter, frame, x, y), isNot(_white), reason: 'ink at $x, $y');
      }
      expect(presenter.screenFrame, same(frame));
    });
  }

  test('unchanged screen upload retries a transient composition failure', () async {
    final compositor = _FailOnceCompositor();
    final upload = ScreenUpload(compositor);
    final frame = infinite([tile(1, mesh: square(5, 5, 15, 15))]);
    final sceneCanvas = VelloCanvas(const ui.Size(64, 64), 1, (_) => 0);
    sceneCanvas.drawRect(const ui.Rect.fromLTRB(5, 5, 15, 15), ui.Paint()..color = const ui.Color(0xFFC62828));
    final scene = sceneCanvas.finish()!;
    final key = Object();
    ScreenUploadRequest request() => ScreenUploadRequest(scene, frame, 1, key, const []);
    upload.submit(request());
    await _until(() => compositor.attempts == 1);
    await _settle();
    upload.submit(request());
    await _until(() => compositor.attempts == 2 && upload.shownFrame == frame);
    upload.dispose();
  });

  test('duplicate submits during a delayed retry do not spend failure attempts', () async {
    final compositor = _RetryDelayedCompositor();
    final upload = ScreenUpload(compositor);
    final frame = infinite(const []);
    final sceneCanvas = VelloCanvas(const ui.Size(64, 64), 1, (_) => 0);
    sceneCanvas.drawRect(const ui.Rect.fromLTRB(5, 5, 15, 15), ui.Paint()..color = const ui.Color(0xFFC62828));
    final scene = sceneCanvas.finish()!;
    final key = Object();
    ScreenUploadRequest request() => ScreenUploadRequest(scene, frame, 1, key, const []);
    upload.submit(request());
    await _until(() => compositor.attempts == 1);
    await _settle();
    upload.submit(request());
    await _until(() => compositor.releases.length == 1);
    for (var i = 0; i < 10; i++) {
      upload.submit(request());
    }
    expect(compositor.attempts, 2);
    compositor.releases.single.complete();
    await _until(() => upload.shownFrame == frame);
    expect(compositor.attempts, 2);
    upload.dispose();
  });

  test('persistent upload failure is bounded and disposal cancels a pending result', () async {
    final failing = _AlwaysFailCompositor();
    final upload = ScreenUpload(failing);
    final frame = infinite(const []);
    final sceneCanvas = VelloCanvas(const ui.Size(64, 64), 1, (_) => 0);
    sceneCanvas.drawRect(const ui.Rect.fromLTRB(5, 5, 15, 15), ui.Paint()..color = const ui.Color(0xFFC62828));
    final scene = sceneCanvas.finish()!;
    final key = Object();
    ScreenUploadRequest request() => ScreenUploadRequest(scene, frame, 1, key, const []);
    upload.submit(request());
    for (var failure = 1; failure <= 4; failure++) {
      await _until(() => failing.attempts == failure);
      await _settle();
      if (failure < 4) upload.submit(request());
    }
    for (var i = 0; i < 10; i++) {
      upload.submit(request());
    }
    expect(failing.attempts, 4);
    upload.dispose();

    final delayed = _DelayedCompositor();
    final cancelled = ScreenUpload(delayed, frames: Frames(() => fail('disposed upload published')));
    cancelled.submit(request());
    await _until(() => delayed.releases.length == 1);
    cancelled.dispose();
    delayed.releases.single.complete();
    await _settle();
    expect(cancelled.shownFrame, isNull);
  });
  final dense = square(-5, 0, 5, 10, copies: 64);

  test('readback cannot acknowledge a generation it has not received', () {
    final cache = VelloTiles(Frames(), rasterizer: _Fake());
    addTearDown(cache.dispose);
    final id = BigInt.one;
    final initial = tile(1, mesh: dense);
    final first = VisibleTile(
      id: id,
      transform: initial.transform,
      bounds: initial.bounds,
      changedMesh: initial.changedMesh,
      contentGeneration: BigInt.one,
    );
    cache.update([first], 1);
    expect(cache.hasRetainedGeneration(id, BigInt.one), isTrue);
    expect(cache.hasRetainedGeneration(id, BigInt.two), isFalse);
    var losses = 0;
    cache.onRetainedLost = () => losses++;
    cache.update([
      VisibleTile(
        id: id,
        transform: initial.transform,
        bounds: initial.bounds,
        contentGeneration: BigInt.two,
      ),
    ], 1);
    expect(cache.hasRetainedGeneration(id, BigInt.two), isFalse);
    expect(cache.inkOf(id), isNull);
    expect(losses, 1);
  });

  test('fractional screen origins use ready Vello readback', () async {
    final cache = VelloTiles(Frames(), rasterizer: _Fake());
    final presenter = FlutterPresenter(vello: cache)
      ..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    final frame = infinite([tile(1, mesh: dense, x: 20, y: 10)]);
    presenter.update(frame);
    await _until(() => cache.ready == 1);
    final recorder = ui.PictureRecorder();
    presenter.paintScreen(
      ui.Canvas(recorder)..translate(0.25, 0.5),
      frame,
      pixelRatio: 1,
      deviceAligned: false,
    );
    final picture = recorder.endRecording();
    final image = await picture.toImage(64, 64);
    addTearDown(picture.dispose);
    addTearDown(image.dispose);
    expect((await image.toByteData())!.getUint32((15 * 64 + 20) * 4), _red);
    expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
  });

  test(
    'production cold and released ink reach the first recording before any asynchronous upload',
    () async {
    final compositor = _DelayedCompositor();
      final presenter = FlutterPresenter(
        screenUpload: ScreenUpload(compositor),
      )..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);

    Future<(int, int)> pixels(FrameOut frame) async {
      presenter.update(frame);
      final recorder = ui.PictureRecorder();
        presenter.paintScreen(
          ui.Canvas(recorder),
          frame,
          pixelRatio: 1,
          deviceAligned: false,
        );
      expect(presenter.screenFrame, same(frame));
      expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
      final picture = recorder.endRecording();
      final image = await picture.toImage(64, 64);
      try {
        final bytes = (await image.toByteData())!;
          return (
            bytes.getUint32((12 * 64 + 12) * 4),
            bytes.getUint32((40 * 64 + 40) * 4),
          );
      } finally {
        image.dispose();
        picture.dispose();
        }
      }

      expect(await pixels(infinite([], live: square(5, 5, 20, 20))), (
        0x00897bff,
        _white,
      ));
      expect(await pixels(infinite([tile(1, mesh: square(35, 35, 45, 45))])), (
        _white,
        _red,
      ));
    expect(compositor.releases, isEmpty);
    expect(presenter.debugInkTileCount, 1);
    },
  );

  test(
    'lifted geometry survives readback eviction and release without resending the mesh',
    () async {
    final acknowledgments = <BigInt, BigInt>{};
    final cache = VelloTiles(Frames(), rasterizer: _Fake(hold: true));
    final presenter = FlutterPresenter(
      vello: cache,
      onRetainedAcks: (acks) {
        acknowledgments
          ..clear()
          ..addEntries(acks.map((ack) => MapEntry(ack.id, ack.generation)));
        },
    )..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    final initial = tile(1, mesh: square(5, 5, 15, 15));
    final geometry = VisibleTile(
      id: initial.id,
      transform: initial.transform,
      changedMesh: initial.changedMesh,
      changedStyles: initial.changedStyles,
      bounds: initial.bounds,
      contentGeneration: BigInt.one,
      );
    final retained = VisibleTile(
      id: geometry.id,
      transform: geometry.transform,
      bounds: geometry.bounds,
      contentGeneration: BigInt.one,
      );
    presenter.update(infinite([geometry]));
    expect(acknowledgments, {BigInt.one: BigInt.one});
    final lifted = infinite(
        [],
        selection: selected(
          lifted: [retained],
          bounds: [0, 0, 60, 60],
          pivot: [30, 30],
          dx: 20,
        ),
      );
    presenter.update(lifted);
    cache.relieve();
    expect(acknowledgments, {BigInt.one: BigInt.one});

    ui.Picture draw(FrameOut frame) {
      final recorder = ui.PictureRecorder();
        presenter.paintScreen(
          ui.Canvas(recorder),
          frame,
          pixelRatio: 1,
          deviceAligned: false,
        );
      return recorder.endRecording();
      }

    final moved = draw(lifted);
    final image = await moved.toImage(64, 64);
    final bytes = (await image.toByteData())!;
    expect(bytes.getUint32((10 * 64 + 29) * 4), _red);
    expect(bytes.getUint32((7 * 64 + 7) * 4), _white);
    image.dispose();
    moved.dispose();

    final released = infinite([
      VisibleTile(
        id: geometry.id,
        bounds: geometry.bounds,
        transform: const Transform(scale: 1, translateX: 20, translateY: 0),
        contentGeneration: BigInt.one,
        ),
      ]);
    presenter.update(released);
    expect(presenter.debugLiftedReused, 1);
    final finalPicture = draw(released);
    final finalImage = await finalPicture.toImage(64, 64);
      expect(
        (await finalImage.toByteData())!.getUint32((10 * 64 + 29) * 4),
        _red,
      );
    finalImage.dispose();
    finalPicture.dispose();
    },
  );

  for (final gpu in [false, true]) {
    test('dense ink reaches screen and exports independently, prefer GPU $gpu', () async {
      final cache = VelloTiles(Frames(), preferGpu: gpu);
      final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
      addTearDown(presenter.dispose);
      presenter.update(infinite([tile(1, mesh: dense, x: 20, y: 10)]));
      await _until(() => cache.ready == 1);
      if (!gpu || Platform.environment.containsKey('CANVELIS_REQUIRE_GPU')) {
        expect(cache.gpuTiles, gpu ? 1 : 0);
      }
      final shifted = infinite([tile(1, x: 30, y: 20)]);
      presenter.update(shifted);
      for (final ratio in [1.0, null]) {
        final draws = cache.debugDraws;
        final recorder = ui.PictureRecorder();
        if (ratio == null) {
          final copy = presenter.createExportPresenter();
          copy.paintExportScreen(ui.Canvas(recorder), shifted, pixelRatio: 1);
          copy.dispose();
        } else {
          presenter.paint(ui.Canvas(recorder), shifted, pixelRatio: ratio);
        }
        final picture = recorder.endRecording();
        final image = await picture.toImage(64, 64);
        final bytes = (await image.toByteData())!;
        expect(bytes.getUint32((25 * 64 + 30) * 4), _red);
        expect(bytes.getUint32((15 * 64 + 20) * 4), _white);
        expect(cache.debugDraws - draws, ratio == null ? 0 : 1, reason: 'isolated export never uses screen rasters');
        image.dispose();
        picture.dispose();
      }
      presenter.update(infinite([tile(1, scale: 2)]));
      expect(cache.ready, 0, reason: 'a new scale is not exact until it settles');
      presenter.update(infinite([]));
      expect(cache.ready, 0);
    });
  }

  test('new content supersedes a pending tile and translucent triangles stay vector', () async {
    final cache = VelloTiles(Frames(), preferGpu: false);
    addTearDown(cache.dispose);
    final overlapping = triangles([for (var i = 0; i < 64; i++) ...[0, 0, 10, 0, 0, 10]]);
    cache.update([tile(1, mesh: dense)], 1);
    cache.update([
      VisibleTile(id: BigInt.one, transform: const Transform(scale: 1, translateX: 0, translateY: 0),
          changedMesh: overlapping, changedStyles: [styled(overlapping, 0x80c62828)], bounds: Float32List(4)),
      tile(2, mesh: dense),
    ], 1);
    await _until(() => cache.ready == 1 && cache.debugPending == 0);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    expect(cache.paint(canvas, tile(1), 1), isFalse);
    expect(cache.paint(canvas, tile(2), 1), isTrue);
    expect(cache.paint(canvas, tile(2), 2), isFalse);
    recorder.endRecording().dispose();
  });

  test('more than eight visible tiles all reach Vello', () async {
    final cache = VelloTiles(Frames(), preferGpu: false);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    final ids = [for (var i = 1; i <= 12; i++) i];
    presenter.update(infinite([
      for (final i in ids) tile(i, mesh: square(0, 0, 10, 10, copies: 64), x: (i % 4) * 16.0, y: (i ~/ 4) * 16.0),
    ]));
    await _until(() => cache.ready == 12);
    final frame = infinite([for (final i in ids) tile(i, x: (i % 4) * 16.0, y: (i ~/ 4) * 16.0)]);
    presenter.update(frame);
    final draws = cache.debugDraws;
    _paint(presenter, frame);
    expect(cache.debugDraws - draws, 12);
  });

  test('one ready tile keeps the kept-image path until every tile is covered', () async {
    final fake = _Fake(hold: true);
    final cache = VelloTiles(Frames(), rasterizer: fake, maxActive: 4);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(infinite([tile(1, mesh: dense, x: 10), tile(2, mesh: dense, x: 40)]));
    final frame = infinite([tile(1, x: 10), tile(2, x: 40)]);
    presenter.update(frame);
    expect(fake.calls, hasLength(2));
    fake.finish(0);
    await pumpEventQueue();
    expect(cache.ready, 1);
    for (var i = 0; i < 3; i++) {
      _paint(presenter, frame);
    }
    fake.finish(1);
    await pumpEventQueue();
    final draws = cache.debugDraws;
    _paint(presenter, frame);
      expect(
        cache.debugDraws - draws,
        2,
        reason: 'full cover paints straight from rasters',
      );
  });

  test('pan reuses rasters and zoom shows nearby scales, then refines once settled', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake, settleDelay: const Duration(milliseconds: 10));
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(infinite([tile(1, mesh: dense, x: 20, y: 10)]));
    await pumpEventQueue();
    expect((cache.ready, cache.debugJobs), (1, 1));
    for (var x = 21.0; x < 30; x++) {
      final frame = infinite([tile(1, x: x, y: 10)]);
      presenter.update(frame);
      expect(await _pixel(presenter, frame, x.toInt() + 2, 15), _red);
    }
    expect(cache.debugJobs, 1, reason: 'panning draws the same raster');

    for (final scale in [1.2, 1.5]) {
      final frame = infinite([tile(1, x: 20, y: 10, scale: scale)]);
      presenter.update(frame);
      expect(cache.moving, isTrue);
      expect(cache.canPaint(tile(1, x: 20, y: 10, scale: scale), 1), isFalse);
      expect(cache.canPaint(tile(1, x: 20, y: 10, scale: scale), 1, interim: true), isTrue);
      final draws = cache.debugDraws;
      expect(await _pixel(presenter, frame, 22, 20), _red);
      expect(cache.debugDraws - draws, 1, reason: 'the scale 1 raster stands in');
    }
    expect(cache.debugJobs, 1, reason: 'a raster within twice the scale needs no new job while zooming');
    await _settle();
    expect((cache.moving, cache.ready, cache.debugJobs), (false, 1, 2));
    expect(fake.calls.last.$1.scale, 1.5);

    presenter.update(infinite([tile(1, x: 20, y: 10, scale: 3.5)]));
    await pumpEventQueue();
    expect(fake.calls.last.$1.scale, 4, reason: 'a far zoom asks for the next power of two first');
    expect(cache.canPaint(tile(1, x: 20, y: 10, scale: 3.5), 1, interim: true), isTrue);
    await _settle();
    expect(fake.calls.last.$1.scale, 3.5);
    expect(cache.ready, 1);
  });

  test('a new device pixel ratio draws the old raster until the exact one is ready', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake, settleDelay: const Duration(milliseconds: 10));
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(infinite([tile(1, mesh: dense, x: 20, y: 10)]));
    await pumpEventQueue();
    presenter.pixelRatio = 2;
    final frame = infinite([tile(1, x: 20, y: 10)]);
    presenter.update(frame);
    expect(cache.canPaint(tile(1, x: 20, y: 10), 2), isFalse);
    expect(await _pixel(presenter, frame, 22, 15, ratio: 2), _red);
    await _settle();
    expect(fake.calls.map((c) => c.$1.scale), [1, 2]);
    expect(cache.canPaint(tile(1, x: 20, y: 10), 2), isTrue);
    expect(await _pixel(presenter, frame, 22, 15, ratio: 2), _red);
    expect(await _pixel(presenter, frame, 10, 15, ratio: 2), _white);
  });

  test('deep zoom rasterizes only clipped cells near the view, with exact edges', () async {
    final cache = VelloTiles(Frames(), preferGpu: false);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    const scale = 1000.0;
    final ink = square(0, 0, 10, 10, copies: 64);
    FrameOut at(double x, double y, {bool mesh = false}) =>
        infinite([tile(1, mesh: mesh ? ink : null, scale: scale, x: x, y: y)]);
    presenter.update(at(32 - 10 * scale, 32 - 5 * scale, mesh: true));
    await _until(() => cache.ready == 1);
    expect(cache.debugJobs, lessThanOrEqualTo(4), reason: 'a 10000-pixel square needs a few cells, not all of them');
    var frame = at(32 - 10 * scale, 32 - 5 * scale);
    expect(await _pixel(presenter, frame, 28, 32), _red);
    expect(await _pixel(presenter, frame, 36, 32), _white);
    final jobs = cache.debugJobs;
    final bytes = cache.bytes;
    frame = at(52 - 10 * scale, 432 - 5 * scale);
    presenter.update(frame);
    await _until(() => cache.ready == 1);
    expect(cache.debugJobs - jobs, lessThanOrEqualTo(2), reason: 'a pan asks only for cells coming into view');
    expect(cache.bytes, greaterThan(bytes), reason: 'cells already made stay');
    for (final y in [32, 39, 40, 41]) {
      expect(await _pixel(presenter, frame, 40, y), _red, reason: 'row $y, next to the seam of two cells at 40');
    }
    expect(await _pixel(presenter, frame, 60, 32), _white);
  });

  test('cells clip to the same fill as the whole tile', () {
    Set<(double, double)> corners(List<double> xy) => {for (var i = 0; i < xy.length; i += 2) (xy[i], xy[i + 1])};
    final ring = <double>[0, 0, 10, 0, 10, 10, 0, 10];
    List<double> clip(ui.Rect rect) {
      final points = InkPoints()..add(-7, -7);
      for (var i = 0; i < ring.length; i += 2) {
        points.add(ring[i], ring[i + 1]);
      }
      points.clip(2, rect);
      expect((points[0], points[1]), (-7, -7));
      return [for (var i = 2; i < points.length; i++) points[i]];
    }

    final clipped = clip(const ui.Rect.fromLTRB(5, -1, 20, 4));
    expect(clipped, hasLength(8));
    expect(corners(clipped), {(5.0, 0.0), (10.0, 0.0), (10.0, 4.0), (5.0, 4.0)});
    expect(clip(const ui.Rect.fromLTRB(20, 20, 30, 30)), isEmpty);
    final around = clip(const ui.Rect.fromLTRB(2, 2, 3, 3));
    expect(around, hasLength(8));
    expect(corners(around), {(2.0, 2.0), (3.0, 2.0), (3.0, 3.0), (2.0, 3.0)},
        reason: 'a contour around the cell fills all of it');
  });

  test('content replaced while rendering is discarded, and the new content shows', () async {
    final fake = _Fake(hold: true);
    var notified = 0;
    final cache = VelloTiles(Frames(() => notified++), rasterizer: fake);
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: dense)], 1);
    cache.update([tile(1, mesh: square(0, 0, 4, 4, copies: 64))], 1);
    cache.markScreenImperfect();
    fake.finish(0);
    await pumpEventQueue();
    expect((cache.debugStale, cache.ready, notified), (1, 0, 0));
    expect(fake.surfaces.single.disposed, isTrue);
    expect(fake.calls, hasLength(2));
    fake.finish(1);
    await pumpEventQueue();
    expect((cache.ready, notified), (1, 1));
    cache.update([tile(1, mesh: dense)], 1);
    expect(cache.ready, 0, reason: 'changed content never shows the old raster');
    expect(fake.surfaces.last.disposed, isTrue);
  });

  test('cache pressure evicts hidden rasters first and stays within budget', () async {
    final fake = _Fake();
    const budget = 3 * 14 * 14 * 4;
    final cache = VelloTiles(Frames(), rasterizer: fake, memory: PictureMemory(limit: budget));
    addTearDown(cache.dispose);
    final ink = square(0, 0, 10, 10, copies: 64);
    List<int> visible(List<int> ids, {bool mesh = true}) {
      cache.update([for (final i in ids) tile(i, mesh: mesh ? ink : null, x: i * 12.0)], 1);
      return ids;
    }

    visible([1, 2, 3]);
    await pumpEventQueue();
    expect(cache.ready, 3);
    expect(fake.surfaces.where((s) => s.disposed), isEmpty);
    visible([4, 5, 6]);
    await pumpEventQueue();
    expect(cache.ready, 3);
    expect(cache.bytes, lessThanOrEqualTo(budget));
    expect(fake.surfaces.take(3).where((s) => s.disposed), hasLength(2), reason: 'hidden rasters go first');
    expect(fake.surfaces.skip(3).where((s) => s.disposed), isEmpty);
    visible([1, 2, 3, 4, 5]);
    await pumpEventQueue();
    expect(cache.bytes, lessThanOrEqualTo(budget));
    expect(cache.ready, 3, reason: 'shown rasters are kept and the rest wait for room');
    expect(fake.surfaces.skip(3).take(2).any((s) => s.disposed), isFalse);
  });

  test('memory pressure keeps only the rasters the settled view shows, and the rest render again', () async {
    final fake = _Fake();
    var ready = 0;
    final cache = VelloTiles(Frames(() => ready++), rasterizer: fake, settleDelay: const Duration(milliseconds: 10));
    addTearDown(cache.dispose);
    final ink = square(0, 0, 10, 10, copies: 64);
    cache.viewport = const ui.Size(64, 64);
    cache.update([tile(1, mesh: ink), tile(2, mesh: ink, x: 12)], 1);
    await pumpEventQueue();
    cache.update([tile(1), tile(2, x: 12)], 1);
    await _settle();
    cache.update([tile(1, scale: 1.5)], 1);
    await _settle();
    expect(cache.ready, 1);
    final held = cache.bytes;
    final shown = fake.surfaces.last;
    cache.relieve();
    await pumpEventQueue();
    expect(cache.bytes, lessThan(held));
    expect(cache.bytes, shown.width * shown.height * 4, reason: 'only the exact raster on screen stays');
    expect(shown.disposed, isFalse);
    expect(fake.surfaces.where((s) => s != shown).every((s) => s.disposed), isTrue);
    expect(cache.ready, 1);
    expect(ready, greaterThan(0), reason: 'the screen repaints');
    final jobs = cache.debugJobs;
    cache.update([tile(1, scale: 1.5), tile(2, mesh: ink, x: 12)], 1);
    await _settle();
    expect(cache.debugJobs, greaterThan(jobs), reason: 'the dropped tile renders again when shown');
    expect(cache.ready, 2);
  });

  test('ink in view takes the room that ink out of view and other unseen pictures hold', () async {
    const one = 14 * 14 * 4, drawn = 12 * 12 * 4;
    final memory = PictureMemory(limit: 12 * one);
    final unseen = _Unseen(8 * one);
    memory.join(unseen);
    final cache = VelloTiles(Frames(), rasterizer: _Fake(), memory: memory)..viewport = const ui.Size(400, 400);
    List<VisibleTile> row(int from, int many) =>
        [for (var id = from; id < from + many; id++) tile(id, mesh: square(0, 0, 10, 10), x: id * 15.0)];
    cache.update(row(1, 3), 1);
    await _until(() => cache.ready == 3);
    expect((cache.bytes, unseen.bytes), (3 * drawn, 8 * one), reason: 'nothing goes while there is room');
    cache.update(row(4, 10), 1);
    await _until(() => cache.ready == 10);
    expect(unseen.bytes, lessThan(8 * one));
    expect((cache.bytes >= 10 * drawn, memory.used <= memory.limit), (true, true));
    cache.dispose();
    expect((memory.used, memory.inkNeed), (unseen.bytes, 0));
  });

  test('ink gives way to a photo that comes into view, farthest tiles first, and then rests', () async {
    const one = 14 * 14 * 4;
    var frames = 0;
    final memory = PictureMemory(limit: 10 * one);
    final fake = _Fake();
    final cache = VelloTiles(Frames(() => frames++), rasterizer: fake, memory: memory)
      ..viewport = const ui.Size(400, 20);
    final row = [for (var id = 1; id <= 10; id++) tile(id, mesh: square(0, 0, 10, 10), x: 125 + id * 15.0)];
    cache.update(row, 1);
    await _until(() => cache.ready == 10);
    expect(memory.photoLimit, 5 * one, reason: 'ink that needs it all is kept half');
    memory.photoNeed = 4 * one;
    cache.update([for (final t in row) tile(t.id.toInt(), x: t.transform.translateX)], 1);
    expect(cache.bytes, lessThanOrEqualTo(6 * one));
    expect([for (final t in row) if (cache.canPaint(t, 1)) t.id.toInt()], [1, 2, 3, 4, 5, 6, 7, 8]);
    final (jobs, before) = (cache.debugJobs, frames);
    for (var n = 0; n < 5; n++) {
      cache.update([for (final t in row) tile(t.id.toInt(), x: t.transform.translateX)], 1);
      await _settle();
    }
    expect((cache.debugJobs, frames), (jobs, before), reason: 'ink that does not fit is not asked for again');
    cache.dispose();
  });

  test('a tile scrolled back with the same content reuses its raster', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake);
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: dense)], 1);
    await pumpEventQueue();
    cache.update([], 1);
    expect(cache.ready, 0);
    cache.update([tile(1, mesh: square(-5, 0, 5, 10, copies: 64))], 1);
    await pumpEventQueue();
    expect((cache.ready, fake.calls.length), (1, 1));
  });

  test('disposal releases rasters and late results', () async {
    final fake = _Fake(hold: true);
    var notified = 0;
    final cache = VelloTiles(Frames(() => notified++), rasterizer: fake, maxActive: 1);
    cache.update([tile(1, mesh: dense), tile(2, mesh: dense, x: 20)], 1);
    cache.markScreenImperfect();
    fake.finish(0);
    await pumpEventQueue();
    expect(fake.calls, hasLength(2));
    cache.dispose();
    expect(fake.surfaces.single.disposed, isTrue);
    fake.finish(1);
    await pumpEventQueue();
    expect(fake.surfaces.last.disposed, isTrue);
    expect(cache.debugStale, 1);
    expect(notified, 0);
    cache.update([tile(3, mesh: dense)], 1);
    expect(fake.calls, hasLength(2));
  });

  test('lifted ink leaves rasters to the selection and reuses them when dropped', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake);
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(infinite([tile(1, mesh: dense, x: 20, y: 10)]));
    await pumpEventQueue();
    final lifted = infinite([], selection: selected(
      lifted: [tile(1, x: 20, y: 10)], bounds: [15, 10, 25, 20], pivot: [20, 15], dx: 20));
    presenter.update(lifted);
    final draws = cache.debugDraws;
    expect(await _pixel(presenter, lifted, 42, 15), _red);
    expect(await _pixel(presenter, lifted, 22, 15), _white);
    expect(cache.debugDraws, draws, reason: 'the floating selection draws lifted ink');
    final dropped = infinite([tile(1, mesh: dense, x: 40, y: 10)]);
    presenter.update(dropped);
    expect(await _pixel(presenter, dropped, 42, 15), _red);
    expect(cache.debugDraws, draws + 1);
    expect(fake.calls, hasLength(1), reason: 'the dropped ink is unchanged');
  });

  test('a pan keeps the same sampling grid for running, adjacent and cached cells', () async {
    final fake = _Fake(hold: true);
    final cache = VelloTiles(Frames(), rasterizer: fake)..viewport = const ui.Size(64, 64);
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: square(0, 10, 1400, 20), x: -200, y: 0.25)], 1);
    await pumpEventQueue();
    expect(fake.calls, hasLength(1));
    cache.update([tile(1, x: -480, y: 0.4375)], 1);
    await pumpEventQueue();
    expect(fake.calls, hasLength(2));
    for (var i = 0; i < 2; i++) {
      expect(fake.calls[i].$1.points, contains(10.25));
      fake.finish(i);
    }
    await pumpEventQueue();
    cache.update([tile(1, x: -480, y: 0.75)], 1);
    expect(cache.ready, 1);
    expect(cache.debugJobs, 2);
  });

  test('a cell request holds only its clipped ink and margin', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake);
    addTearDown(cache.dispose);
    cache.viewport = const ui.Size(64, 64);
    cache.update([tile(1, mesh: square(0, 0, 10, 10, copies: 64), scale: 200, x: -900, y: -900)], 1);
    await pumpEventQueue();
    expect(fake.calls, isNotEmpty);
    for (final (request, _) in fake.calls) {
      expect(request.counts, everyElement(4), reason: 'a square clipped to a cell stays a quad');
      expect(request.points.every((v) => v * request.scale >= -2.001 && v * request.scale <= 514.001), isTrue,
          reason: 'clipped ink stays inside the cell and its margin');
    }
  });

  test('a settled zoom refines when the exact raster fits alone but not beside the preview', () async {
    final fake = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: fake, memory: PictureMemory(limit: 19 * 19 * 4),
        settleDelay: const Duration(milliseconds: 10));
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: square(0, 0, 10, 10, copies: 64))], 1);
    await pumpEventQueue();
    expect(cache.ready, 1);
    cache.update([tile(1, scale: 1.5)], 1);
    await _settle();
    for (var i = 0; i < 10; i++) {
      cache.update([tile(1, scale: 1.5)], 1);
      await pumpEventQueue();
    }
    expect(cache.ready, 1);
    expect(cache.bytes, lessThanOrEqualTo(19 * 19 * 4));
    expect(fake.calls, hasLength(2), reason: 'one refinement, then a stable view');
  });

  test('under pressure a settled view refines the tiles that fit and then stays put', () async {
    final fake = _Fake();
    const budget = 2 * 19 * 19 * 4 + 12 * 12 * 4;
    final cache = VelloTiles(Frames(), rasterizer: fake, memory: PictureMemory(limit: budget),
        settleDelay: const Duration(milliseconds: 10));
    addTearDown(cache.dispose);
    final ink = square(0, 0, 10, 10, copies: 64);
    cache.update([for (var i = 1; i <= 3; i++) tile(i, mesh: ink, x: i * 20.0)], 1);
    await pumpEventQueue();
    expect(cache.ready, 3);
    final zoomed = [for (var i = 1; i <= 3; i++) tile(i, x: i * 20.0, scale: 1.5)];
    cache.update(zoomed, 1);
    await _settle();
    final calls = fake.calls.length;
    for (var i = 0; i < 10; i++) {
      cache.update(zoomed, 1);
      await pumpEventQueue();
      expect(cache.bytes, lessThanOrEqualTo(budget));
    }
    expect(cache.ready, 2, reason: 'two exact tiles fit beside the third one\'s preview');
    expect(fake.calls, hasLength(calls), reason: 'no tile is traded for another once settled');
    expect(calls, 3 + 2);
    expect(zoomed.where((t) => cache.canPaint(t, 1, interim: true)), hasLength(3), reason: 'the third keeps its preview');
  });

  test('a settled tile too large for the cache returns to sharp vectors', () async {
    var updates = 0;
    final cache = VelloTiles(Frames(() => updates++), rasterizer: _Fake(), memory: PictureMemory(limit: 14 * 14 * 4),
        settleDelay: const Duration(milliseconds: 10));
    final presenter = FlutterPresenter(vello: cache)..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(infinite([tile(1, mesh: dense, x: 20, y: 10)]));
    await pumpEventQueue();
    final frame = infinite([tile(1, x: 20, y: 10, scale: 2)]);
    presenter.update(frame);
    _paint(presenter, frame);
    expect(cache.debugDraws, 1);
    final before = updates;
    await _settle();
    expect(cache.ready, 0);
    expect(await _pixel(presenter, frame, 22, 15), _red);
    expect(cache.debugDraws, 1, reason: 'no preview once the camera has settled');
    expect(updates, greaterThan(before), reason: 'settling triggers a repaint even without a new raster');
  });

  for (final ahead in [false, true]) {
    test('a ${ahead ? 'prefetched' : 'visible'} raster retries when the ink limit rises', () async {
      final fake = _Fake(hold: true);
      const cell = 518 * 518 * 4;
      final memory = PictureMemory(limit: 6 * cell);
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory)..viewport = const ui.Size(500, 400);
      addTearDown(cache.dispose);
      cache.update([tile(1, mesh: ahead ? square(0, 0, 2000, 400) : square(0, 0, 390, 390))], 1);
      await pumpEventQueue();
      if (ahead) {
        fake.finish(0);
        await pumpEventQueue();
      }
      memory.photoNeed = memory.limit - (ahead ? cell * 5 ~/ 4 : 0);
      fake.finish(ahead ? 1 : 0);
      await pumpEventQueue();
      final view = tile(1, x: ahead ? -300 : 0);
      expect(cache.canPaint(view, 1), isFalse);
      final calls = fake.calls.length;
      memory.photoNeed = 0;
      cache.update([tile(1)], 1);
      await pumpEventQueue();
      expect(fake.calls, hasLength(calls + 1));
      fake.finish(calls);
      await pumpEventQueue();
      expect(cache.canPaint(view, 1), isTrue);
    });
  }

  test('a raster error stays failed when the ink limit rises', () async {
    final fake = _Fake(hold: true);
    final memory = PictureMemory()..photoNeed = 1024;
    final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: square(0, 0, 12, 12))], 1);
    await pumpEventQueue();
    fake.calls.single.$2.complete(null);
    await pumpEventQueue();
    memory.photoNeed = 0;
    cache.update([tile(1)], 1);
    await pumpEventQueue();
    expect(fake.calls, hasLength(1));
  });

  test('a raster larger than the whole budget is dropped and not asked for again', () async {
    final big = _Fake();
    final cache = VelloTiles(Frames(), rasterizer: _Oversized(big), memory: PictureMemory(limit: 19 * 19 * 4));
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: square(0, 0, 10, 10, copies: 64))], 1);
    await pumpEventQueue();
    for (var i = 0; i < 5; i++) {
      cache.update([tile(1)], 1);
      await pumpEventQueue();
    }
    expect((cache.ready, cache.bytes, big.calls.length), (0, 0, 1));
    expect(big.surfaces.single.disposed, isTrue);
  });

  test('an old zoom level finishing after the exact raster cannot evict it', () async {
    final fake = _Fake(hold: true);
    const budget = 44 * 44 * 4;
    final cache = VelloTiles(Frames(), rasterizer: fake, memory: PictureMemory(limit: budget), maxActive: 4,
        settleDelay: const Duration(milliseconds: 10));
    addTearDown(cache.dispose);
    cache.update([tile(1, mesh: square(0, 0, 10, 10, copies: 64))], 1);
    fake.finish(0);
    await pumpEventQueue();
    cache.update([tile(1, scale: 3.5)], 1);
    expect(fake.calls.last.$1.scale, 4);
    await _settle();
    expect(fake.calls.last.$1.scale, 3.5);
    fake.finish(2);
    await pumpEventQueue();
    expect(cache.ready, 1);
    fake.finish(1);
    await pumpEventQueue();
    expect(cache.ready, 1, reason: 'the exact raster stays');
    expect(cache.bytes, lessThanOrEqualTo(budget));
    expect(fake.surfaces[1].disposed, isFalse);
    expect(fake.surfaces[2].disposed, isTrue, reason: 'the unwanted level gives way');
  });

  test('cells finishing in reverse order all land', () async {
    final fake = _Fake(hold: true);
    final cache = VelloTiles(Frames(), rasterizer: fake, maxActive: 16);
    addTearDown(cache.dispose);
    cache.viewport = const ui.Size(64, 64);
    cache.update([tile(1, mesh: square(0, 0, 10, 10, copies: 64), scale: 200, x: -1000 + 32, y: -1000 + 32)], 1);
    expect(fake.calls.length, greaterThan(1));
    for (var i = fake.calls.length - 1; i >= 0; i--) {
      expect(cache.ready, 0);
      fake.finish(i);
      await pumpEventQueue();
    }
    expect((cache.ready, cache.debugStale), (1, 0));
  });

  test('moving zoom counts covered target bytes against budget and still refines at rest', () async {
    final fake = _Fake();
    final one = square(0, 0, 20, 20);
    final budget = (24 * 24 * 4) * 2 + 512;
    final cache = VelloTiles(
      Frames(),
      rasterizer: fake,
      memory: PictureMemory(limit: budget),
      settleDelay: const Duration(milliseconds: 20),
    );
    addTearDown(cache.dispose);
    cache.viewport = const ui.Size(200, 200);

    List<VisibleTile> makeTiles(double scale, {bool withMesh = false}) => [
          for (var i = 0; i < 6; i++)
            tile(
              i + 1,
              mesh: withMesh ? one : null,
              scale: scale,
              x: 80 + (i - 2.5) * 25,
              y: 80,
            ),
        ];

    cache.update(makeTiles(0.7, withMesh: true), 1);
    await _until(() => cache.debugPending == 0 && cache.ready > 0);
    final readyAtStart = cache.ready;
    expect(readyAtStart, greaterThanOrEqualTo(2));
    final jobsBeforeZoom = cache.debugJobs;
    final evictionsBeforeZoom = cache.debugEvictions;

    for (final s in const [0.72, 0.75, 0.78, 0.82]) {
      cache.update(makeTiles(s), 1);
      await pumpEventQueue();
    }

    expect(cache.debugJobs, jobsBeforeZoom, reason: 'covered moving tiles already fill the memory');
    expect(cache.debugEvictions, evictionsBeforeZoom, reason: 'moving zoom must not thrash evictions');
    expect(cache.bytes, lessThanOrEqualTo(budget));

    await _settle();
    await _until(() => cache.debugPending == 0);
    expect(cache.ready, greaterThanOrEqualTo(2), reason: 'at rest exact scale rasters refine within budget');
    expect(fake.calls.last.$1.scale, closeTo(0.82, 1e-6));
  });

  test('moving zoom still schedules uncovered tiles when the memory has headroom', () async {
    final fake = _Fake();
    final one = square(0, 0, 20, 20);
    final oneBytes = 24 * 24 * 4;
    final cache = VelloTiles(
      Frames(),
      rasterizer: fake,
      memory: PictureMemory(limit: oneBytes * 10),
      settleDelay: const Duration(milliseconds: 20),
    );
    addTearDown(cache.dispose);
    cache.viewport = const ui.Size(200, 200);

    cache.update([tile(1, mesh: one, scale: 1.0, x: 80, y: 80)], 1);
    await _until(() => cache.debugPending == 0 && cache.ready == 1);
    final jobsBefore = cache.debugJobs;

    cache.update([
      tile(1, scale: 1.1, x: 80, y: 80),
      tile(2, mesh: one, scale: 1.1, x: 110, y: 80),
    ], 1);
    await _until(() => cache.debugPending == 0);
    expect(cache.debugJobs, greaterThan(jobsBefore));
  });

  group('pending rasters', () {
    const drawn = 12 * 12 * 4;
    final ink = square(0, 0, 10, 10);
    List<VisibleTile> row(int from, int many, {bool mesh = true}) =>
        [for (var id = from; id < from + many; id++) tile(id, mesh: mesh ? ink : null, x: (id - from) * 15.0)];

    test('count from their start to their landing, once each', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      cache.update(row(1, 3), 1);
      expect((fake.calls.length, memory.used), (2, 2 * drawn));
      fake.finish(0);
      await pumpEventQueue();
      expect((fake.calls.length, memory.used), (3, 3 * drawn));
      fake.finish(1);
      fake.finish(2);
      await pumpEventQueue();
      expect((cache.ready, cache.debugPending, memory.used), (3, 0, 3 * drawn));
    });

    test('of replaced ink count until they finish, and a failed one gives its bytes back', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      cache.update([tile(1, mesh: ink)], 1);
      cache.update([tile(1, mesh: square(0, 0, 4, 4))], 1);
      const small = 6 * 6 * 4;
      expect(memory.used, drawn + small);
      fake.finish(0);
      await pumpEventQueue();
      expect((memory.used, cache.debugStale, fake.surfaces.single.disposed), (small, 1, true));
      fake.calls[1].$2.completeError(StateError('lost'));
      await pumpEventQueue();
      expect((memory.used, cache.ready, cache.debugPending), (0, 0, 0));
    });

    test('of two blended layers count each layer, and free both when the ink changes midway', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      final mesh = square(0, 0, 10, 10, copies: 2);
      StyleRun run(int contour, {required bool highlighter}) => StyleRun(
        color: 0xffc62828,
        isHighlighter: highlighter,
        indexStart: 0,
        indexCount: 0,
        outlineStart: contour,
        outlineCount: 1,
        outlinePointStart: contour * 8,
        bounds: Float32List(4),
      );
      VisibleTile layered() => VisibleTile(
        id: BigInt.one,
        transform: const Transform(scale: 1, translateX: 0, translateY: 0),
        changedMesh: mesh,
        changedStyles: [run(0, highlighter: false), run(1, highlighter: true)],
        bounds: Float32List(4),
      );
      cache.update([layered()], 1);
      expect(memory.used, drawn);
      fake.finish(0);
      await pumpEventQueue();
      expect((fake.calls.length, memory.used), (2, 2 * drawn));
      fake.finish(1);
      await pumpEventQueue();
      expect((cache.ready, memory.used), (1, 2 * drawn));
      cache.update([], 1);
      memory.relieve(hidden: false);
      cache.update([tile(1, mesh: square(0, 0, 4, 4))], 1);
      fake.finish(2);
      await pumpEventQueue();
      cache.update([layered()], 1);
      fake.finish(3);
      await pumpEventQueue();
      expect(memory.used, 2 * drawn);
      cache.update([], 1);
      cache.update([tile(1, mesh: ink)], 1);
      fake.finish(4);
      await pumpEventQueue();
      expect((memory.used, fake.surfaces[3].disposed, fake.surfaces[4].disposed), (drawn, true, true));
    });

    test('make room before they start, so the peak stays within the total', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory(limit: 4 * 14 * 14 * 4);
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      var peak = 0, held = 0;
      Future<void> finishAll() async {
        for (var i = fake.surfaces.length; i < fake.calls.length; i++) {
          final live = fake.surfaces.where((s) => !s.disposed).length + cache.debugPending.clamp(0, 2);
          held = live * drawn > held ? live * drawn : held;
          peak = memory.used > peak ? memory.used : peak;
          fake.finish(i);
          await pumpEventQueue();
        }
      }
      for (final from in [1, 11, 21]) {
        cache.update(row(from, 4), 1);
        await finishAll();
        expect(cache.ready, 4);
      }
      expect(held, lessThanOrEqualTo(memory.limit));
      expect(peak, held, reason: 'every pending raster is counted');
    });

    test('ahead of the view do not start without room', () async {
      final fake = _Fake(hold: true);
      const cell = 518 * 518 * 4;
      final memory = PictureMemory(limit: 6 * cell);
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory, maxActive: 1)..viewport = const ui.Size(500, 400);
      addTearDown(cache.dispose);
      cache.update([tile(1, mesh: square(0, 0, 2000, 400))], 1);
      await pumpEventQueue();
      final seen = memory.used;
      expect(fake.calls, hasLength(1));
      expect(seen, greaterThan(0));
      memory.join(_Pinned(memory.limit - seen));
      fake.finish(0);
      await pumpEventQueue();
      expect((cache.ready, fake.calls.length), (1, 1));
      expect(memory.used, lessThanOrEqualTo(memory.limit));
    });

    test('running ahead of the view are not counted again by the next plan', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory)..viewport = const ui.Size(500, 400);
      addTearDown(cache.dispose);
      cache.update([tile(1, mesh: square(0, 0, 2000, 400))], 1);
      await pumpEventQueue();
      fake.finish(0);
      await pumpEventQueue();
      expect(fake.calls, hasLength(2));
      memory.join(_Pinned(memory.limit - memory.used));
      cache.update([tile(1)], 1);
      fake.finish(1);
      await pumpEventQueue();
      expect(cache.canPaint(tile(1, x: -100), 1), isTrue);
      expect(memory.used, lessThanOrEqualTo(memory.limit));
    });

    test('no longer wanted are thrown away before other unseen pictures', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory(limit: 4 * drawn);
      final unseen = _Unseen(3 * drawn);
      memory.join(unseen);
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      cache.update(row(1, 1), 1);
      cache.update([tile(1, scale: 5)], 1);
      final shown = _Pinned(drawn);
      memory.join(shown);
      fake.finish(0);
      await pumpEventQueue();
      expect((cache.bytes, unseen.bytes, shown.asked), (0, 3 * drawn, 0));
      expect(fake.surfaces.single.disposed, isTrue);
    });

    test('of a closed canvas count until they finish', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      cache.update(row(1, 2), 1);
      cache.dispose();
      expect(memory.used, 2 * drawn);
      fake.finish(0);
      await pumpEventQueue();
      expect(memory.used, drawn);
      fake.finish(1);
      await pumpEventQueue();
      expect((memory.used, fake.surfaces.every((s) => s.disposed)), (0, true));
    });

    test('hidden by a memory warning stop, and the same view renders again on resume', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final frames = _CountedFrames();
      final cache = VelloTiles(frames, rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      cache.update(row(1, 600), 1);
      expect(fake.calls, hasLength(2));
      memory.relieve(hidden: true);
      expect(memory.used, 2 * drawn, reason: 'the rasters under way still count');
      fake.finish(0);
      fake.finish(1);
      await pumpEventQueue();
      expect((fake.calls.length, memory.used, cache.debugPending), (2, 0, 0));
      cache.update(row(1, 600, mesh: false), 1);
      await pumpEventQueue();
      expect((fake.calls.length, cache.debugPending), (2, 0), reason: 'nothing starts while hidden');
      memory.resume();
      for (var i = 2; i < fake.calls.length; i++) {
        fake.finish(i);
        await pumpEventQueue(times: 2);
      }
      expect((cache.ready, fake.calls.length, memory.used), (600, 602, 600 * drawn));
    });

    test('that outlast a hidden warning land after resume without a second raster', () async {
      final fake = _Fake(hold: true);
      final memory = PictureMemory();
      final cache = VelloTiles(Frames(), rasterizer: fake, memory: memory);
      addTearDown(cache.dispose);
      cache.update(row(1, 1), 1);
      memory
        ..relieve(hidden: true)
        ..resume();
      expect(memory.used, drawn);
      fake.finish(0);
      await pumpEventQueue();
      expect((cache.ready, fake.calls.length, memory.used), (1, 1, drawn));
    });
  });
}

class _Pinned implements PictureHolder {
  _Pinned(this.bytes);

  @override
  int bytes;
  var asked = 0;

  @override
  void letGo(Kept rank, int bytes) {
    if (rank != Kept.spare) asked++;
  }
}

class _Oversized implements VelloRasterizer {
  _Oversized(this.inner);

  final _Fake inner;

  @override
  Future<VelloResult?> raster(VelloRequest request) async {
    await inner.raster(request);
    inner.surfaces.removeLast();
    final surface = _Surface(1000, 1000, request.color);
    inner.surfaces.add(surface);
    return VelloResult(surface, 0, 0);
  }
}
