import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart' show InkPoints, VelloInk, VelloRasterizer, VelloRequest, VelloResult, VelloTiles;
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _PendingTiles implements VelloRasterizer {
  @override
  Future<VelloResult?> raster(VelloRequest request) => Completer<VelloResult?>().future;
}

class _RetryTiles extends VelloTiles {
  _RetryTiles() : super(Frames(), preferGpu: false, rasterizer: _PendingTiles());

  int paints = 0;

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) => tile.id == BigInt.from(3);

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    if (++paints == 1) throw const ScreenInkBudgetExceeded();
    return true;
  }
}

class _RasterCalls extends BaseHandler {
  int count = 0;
  List<Uint8List>? inputs;

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    if (task.constMeta.debugName == 'vello_screen_runs') {
      count++;
      if (inputs case final capture?) {
        final [int width, int height, List<int> words, Float64List values, Float32List points, Uint32List counts] =
            task.argValues;
        for (final data in <TypedData>[Uint32List.fromList([width, height, ...words]), values, points, counts]) {
          capture.add(Uint8List.fromList(Uint8List.sublistView(data)));
        }
      }
    }
    return super.executeSync(task);
  }
}

VisibleTile _tile({int id = 1, int? color, double x = 0}) => VisibleTile(
  id: BigInt.from(id),
  contentGeneration: BigInt.one,
  bounds: Float32List(4),
  transform: Transform(scale: 1, translateX: x, translateY: 0),
  changedMesh: color == null ? null : rectMesh(4, 6, 42, 38),
  changedStyles: color == null ? null : [outlineRun(color, highlighter: id == 1)],
);

SelectionOut _moving(double dx, {bool retained = false, int color = 0xffff9900, double angle = 0.15,
    double scale = 1, bool highlighter = true}) => SelectionOut(
  outline: Float32List.fromList([8, 8, 36, 8, 36, 36, 8, 36]),
  bounds: Float32List.fromList([8, 8, 36, 36]),
  pivot: Float32List.fromList([22, 22]),
  moved: Float32List.fromList([dx, 0]),
  scale: scale,
  angle: angle,
  hasInk: true,
  hasEmbed: false,
  mesh: retained ? null : rectMesh(-14, -14, 14, 14),
  styles: retained ? null : [outlineRun(color, highlighter: highlighter)],
);

Future<Uint8List> _pixels(FlutterPresenter presenter, FrameOut frame, double ratio) async {
  presenter.update(frame);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..scale(ratio)
    ..clipRect(const ui.Rect.fromLTWH(9, 2, 42, 45));
  presenter.paint(canvas, frame, pixelRatio: ratio);
  final picture = recorder.endRecording();
  final image = await picture.toImage(96, 96);
  picture.dispose();
  final data = await image.toByteData();
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = _RasterCalls();
  setUpAll(() => RustLib.init(handler: calls));

  void releaseVisible(FlutterPresenter presenter) {
    final memory = presenter.embeds.memory;
    expect(memory.used, greaterThan(0));
    expect(memory.used, presenter.screenUpload.bytes);
    presenter.screenUpload.releaseHeld();
  }

  test('single tile selection matches ordinary rendering through transforms and clipping', () async {
    final presenter = FlutterPresenter(packSelection: true)..viewport = const ui.Size.square(64);
    final reference = FlutterPresenter(packSelection: false)..viewport = presenter.viewport;
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    for (final (i, (x, angle, scale)) in [
      (0.0, 0.0, 1.0),
      (2.0, 0.0, 1.0),
      (3.5, 0.4, 1.0),
      (4.0, 0.4, 1.15),
      (-12.0, -0.3, 1.6),
    ].indexed) {
      final frame = infiniteFrame(
        [_tile(color: i == 0 ? 0xff0077ff : null)],
        selection: _moving(x, angle: angle, scale: scale, retained: i != 0, highlighter: false),
      );
      calls.count = 0;
      final actual = await _pixels(presenter, frame, 1.5);
      expect(calls.count, [2, 0, 1, 1, 1][i]);
      expect(actual, await _pixels(reference, frame, 1.5));
    }
  });

  test('axis packing accepts translated and scaled CPU selection and falls back for rotation and clipping', () async {
    final presenter = FlutterPresenter(packAxisSelection: true)..viewport = const ui.Size.square(64);
    final reference = FlutterPresenter(packAxisSelection: false, packSelection: false)..viewport = presenter.viewport;
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    for (final (i, (x, angle, scale, accepted)) in [
      (0.125, 0.0, 1.0, 1),
      (2.25, 0.0, 1.125, 2),
      (3.5, 0.4, 1.0, 2),
      (-12.0, 0.0, 1.6, 2),
    ].indexed) {
      final frame = infiniteFrame(
        [_tile(color: i == 0 ? 0xff0077ff : null)],
        selection: _moving(x, angle: angle, scale: scale, retained: i != 0, highlighter: false),
      );
      expect(await _pixels(presenter, frame, 1.5), await _pixels(reference, frame, 1.5));
      expect(presenter.axisSelections, accepted);
    }
  });

  test('axis selection keeps local AA coordinates and overlapping fills byte exact', () async {
    final red = VelloInk.of(rectMesh(0.1234567, 0.3, 12.7, 13.2), [outlineRun(0xffff0000)])!;
    final blue = VelloInk.of(rectMesh(2.1, 3.2, 15.9, 14.1), [outlineRun(0xff0000ff)])!;
    addTearDown(() => calls.inputs = null);
    for (final (x, scale, skew, accepted) in [
      (10.2, 1.0, 0.0, true),
      (30.125, -1.25, 0.0, true),
      (10000.123456, 1.125, 0.0, true),
      (10.2, 1.0, 0.25, false),
      (-4.1, 1.0, 0.0, false),
      (-40.0, 1.0, 0.0, false),
    ]) {
      final pose = (a: scale, b: skew, c: -skew, d: 1.375, x: x, y: 5.3);
      for (final order in [[red, blue], [blue, red]]) {
        Future<(List<Uint8List>, Uint8List)> render(bool axis) async {
          final inputs = calls.inputs = <Uint8List>[];
          final ink = ScreenInk(const ui.Size(11000, 64), 1.5);
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)..scale(1.5);
          if (x > 10000) canvas.translate(-10000, 0);
          final packed = axis && ink.tryDrawAxisSelection(canvas, [for (final piece in order) (piece, pose)]);
          expect(packed, axis && accepted);
          if (!packed) {
            for (final piece in order) {
              ink.add(canvas, piece, pose);
            }
            ink.flush(canvas);
          }
          final picture = recorder.endRecording();
          final image = await picture.toImage(96, 96);
          picture.dispose();
          final pixels = await image.toByteData();
          image.dispose();
          return (inputs, pixels!.buffer.asUint8List());
        }

        final actual = await render(true);
        final reference = await render(false);
        if (accepted) expect(actual.$1, hasLength(4));
        expect(actual.$1, reference.$1);
        expect(actual.$2, reference.$2);
      }
    }
  });

  test('axis selection rejects oversized and over-budget batches without charging or drawing', () {
    final shape = VelloInk.of(rectMesh(0, 0, 50, 50), [outlineRun(0xffff0000)])!;
    const at = (a: 1.0, b: 0.0, c: 0.0, d: 1.0, x: 10.0, y: 10.0);
    const far = (a: 1.0, b: 0.0, c: 0.0, d: 1.0, x: 1100.0, y: 10.0);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final ink = ScreenInk(const ui.Size(1440, 900), 1, maxPixels: 52 * 52);
    calls.count = 0;
    expect(ink.tryDrawAxisSelection(canvas, [(shape, at), (shape, far)]), isFalse);
    ink.chargeReplay((pixels: 1, runs: 0));
    expect(ink.tryDrawAxisSelection(canvas, [(shape, at)]), isFalse);
    expect(ink.usage, (pixels: 1, runs: 0));
    expect(calls.count, 0);
    ink.add(canvas, shape, at);
    expect(() => ink.flush(canvas), throwsA(isA<ScreenInkBudgetExceeded>()));
    final limited = ScreenInk(const ui.Size.square(64), 1, maxRuns: 0);
    expect(() => limited.tryDrawAxisSelection(canvas, [(shape, at)]), throwsA(isA<ScreenInkBudgetExceeded>()));
    expect(limited.rendered, isFalse);
    recorder.endRecording().dispose();
  });

  final committedSelection = SelectionOut(
    outline: Float32List(0),
    bounds: Float32List.fromList([4, 6, 42, 38]),
    pivot: Float32List(0),
    moved: Float32List(0),
    scale: 1,
    angle: 0,
    hasInk: true,
    hasEmbed: false,
  );

  test('a discarded screen contributes no committed axis batches', () async {
    final tiles = _RetryTiles();
    final presenter = FlutterPresenter(packCommittedAxis: true, vello: tiles)..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final frame = infiniteFrame([
      _tile(id: 2, color: 0xff0077ff),
      _tile(id: 3, color: 0xffff9900),
    ], selection: committedSelection);

    await _pixels(presenter, frame, 1);
    expect(tiles.paints, 2);
    expect(presenter.committedAxisBatches, 0);
  });

  test('committed CPU batches preserve raster inputs and fall back atomically', () async {
    addTearDown(() => calls.inputs = null);
    for (final (id, x, accepted) in [(3, 2.125, 1), (3, -6.25, 0), (1, 2.125, 0)]) {
      final frame = infiniteFrame([
        _tile(id: 2, color: 0xff0077ff, x: 0.123456),
        _tile(id: id, color: 0xffff9900, x: x),
      ], selection: committedSelection);
      Future<(List<Uint8List>, Uint8List)> render(bool pack) async {
        final presenter = FlutterPresenter(
          packCommittedAxis: pack,
          vello: VelloTiles(Frames(), preferGpu: false, rasterizer: _PendingTiles()),
        )
          ..viewport = const ui.Size.square(64)
          ..overlap = HighlighterOverlap.darken;
        addTearDown(presenter.dispose);
        final inputs = <Uint8List>[];
        calls.inputs = inputs;
        final pixels = await _pixels(presenter, frame, 1.5);
        expect(presenter.committedAxisBatches, pack ? accepted : 0);
        expect(inputs, isNotEmpty);
        return (inputs, pixels);
      }

      final (inputs, pixels) = await render(false);
      final (packed, actual) = await render(true);
      expect(packed, inputs);
      expect(actual, pixels);
    }
  });

  test('CPU readback reuses translated runs while committed tiles are pending', () async {
    final presenter = FlutterPresenter(
      packSelection: true,
      vello: VelloTiles(Frames(), preferGpu: false, rasterizer: _PendingTiles()),
    )..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final first = infiniteFrame([_tile(color: 0xff0077ff)], selection: _moving(0, angle: 0, highlighter: false));
    await _pixels(presenter, first, 1);
    calls.count = 0;
    await _pixels(presenter, infiniteFrame([_tile()], selection: _moving(2, angle: 0, retained: true)), 1);
    expect(calls.count, 0);
  });

  test('a rejected selection leaves no partial geometry in the next batch', () {
    final ink = ScreenInk(const ui.Size(1440, 900), 1);
    final geometry = VelloInk.of(rectMesh(0, 0, 50, 50), [outlineRun(0xffff0000)])!;
    const at = (a: 1.0, b: 0.0, c: 0.0, d: 1.0, x: 10.0, y: 10.0);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    for (final x in [-1.0, 1100.0]) {
      final far = (a: 1.0, b: 0.0, c: 0.0, d: 1.0, x: x, y: 10.0);
      expect(ink.tryDrawSelection(canvas, [(geometry, at), (geometry, far)]), isFalse);
    }
    expect(ink.tryDrawSelection(canvas, [(geometry, at), (geometry, at)]), isTrue);
    recorder.endRecording().dispose();
    expect(ink.usage.pixels, 52 * 52);
  });

  test('floating ink admits neither cache until the camera stops', () async {
    final presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    await _pixels(presenter, infiniteFrame([_tile(color: 0xff0066ee)], selection: _moving(0)), 1);
    final moved = infiniteFrame([_tile(x: 2)], selection: _moving(0, retained: true));
    calls.count = 0;
    await _pixels(presenter, moved, 1);
    expect(calls.count, 2);
    expect(presenter.embeds.memory.used, 0);
    await _pixels(presenter, moved, 1);
    expect(calls.count, 4);
    await _pixels(presenter, moved, 1);
    expect(calls.count, 4);
  });

  test('floating motion reuses identical packed pixels and rerasterizes fractional and clipped edges', () async {
    final presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final reference = FlutterPresenter()..viewport = presenter.viewport;
    addTearDown(reference.dispose);
    reference.embeds.memory.relieve(hidden: true);

    Future<void> check(double x, int expected, {bool first = false, int? color}) async {
      final frame = infiniteFrame(
        [_tile(color: first ? 0xff0066ee : null)],
        selection: _moving(x, retained: !first && color == null, color: color ?? 0xffff9900, angle: 0),
      );
      calls.count = 0;
      final actual = await _pixels(presenter, frame, 1.5);
      expect(calls.count, expected, reason: 'translation $x');
      expect(actual, await _pixels(reference, frame, 1.5));
    }

    await check(0, 2, first: true);
    final kept = presenter.embeds.memory.used;
    await check(2, 0);
    expect(presenter.embeds.memory.used, kept);
    await check(3, 1);
    await check(5, 0);
    await check(-12, 1);
    await check(-10, 1);
    await check(0, 1);
    await check(2, 0);
    await check(2, 1, color: 0xff10cc10);
    await check(4, 0);
    presenter.embeds.memory.relieve(hidden: false);
    releaseVisible(presenter);
    expect(presenter.embeds.memory.used, 0);
    await check(6, 2);
    await check(8, 0);
    presenter.invalidateScreen();
    expect(presenter.embeds.memory.used, 0);
    await check(10, 2);
    presenter.update(infiniteFrame([_tile()]));
    releaseVisible(presenter);
    expect(presenter.embeds.memory.used, 0);
  });

  test('one floating batch owns its inputs and output and fits only within spare memory', () {
    final memory = PictureMemory();
    final memo = FloatingRuns(memory);
    memory.join(memo);
    final commands = [0, 0xff0066ee, 1];
    final values = Float64List.fromList([1, 0, 0, 1, 0, 0]);
    final points = InkPoints()
      ..add(1, 1)
      ..add(7, 1)
      ..add(7, 7)
      ..add(1, 7);
    Uint32List draw(FloatingRuns cache, int expectedCalls) {
      calls.count = 0;
      late Uint32List result;
      ScreenInk.rasterTiles(0, 0, 10, 10, commands, values, points, [4], const [],
          (runs, x, y) => result = runs!, floatingRuns: cache);
      expect(calls.count, expectedCalls);
      return result;
    }

    final first = draw(memo, 1);
    final original = Uint32List.fromList(first);
    final size = 4 + 12 + 48 + 32 + 4 + first.lengthInBytes;
    expect(memory.used, size);
    first[3] = 0;
    expect(draw(memo, 0), original);
    commands[1] = 0xffaa3311;
    expect(draw(memo, 1), isNot(equals(original)));
    values[4] = 1;
    draw(memo, 1);
    memory.relieve(hidden: false);
    expect(memory.used, 0);
    final tight = PictureMemory(limit: size - 1);
    final denied = FloatingRuns(tight);
    tight.join(denied);
    commands[1] = 0xff0066ee;
    values[4] = 0;
    expect(draw(denied, 1), original);
    expect(tight.used, 0);
    expect(draw(denied, 1), original);
  });

  test('only floating ink rasterizes again, preserving clipped highlighters and outline', () async {
    final presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final reference = FlutterPresenter()..viewport = presenter.viewport;
    addTearDown(reference.dispose);
    reference.embeds.memory.relieve(hidden: true);

    Future<void> check(VisibleTile tile, int expected, {double dx = 5, double ratio = 1.5}) async {
      final frame = infiniteFrame([tile], selection: _moving(dx));
      calls.count = 0;
      final actual = await _pixels(presenter, frame, ratio);
      expect(calls.count, expected);
      expect(actual, await _pixels(reference, frame, ratio));
    }

    await check(_tile(color: 0xff0077ff), 2, dx: 1);
    await check(_tile(), 1);
    await check(_tile(color: 0xff22bb00), 2);
    await check(_tile(x: 4), 2);
    await check(_tile(x: 4), 2, ratio: 1);
    presenter.overlap = reference.overlap = HighlighterOverlap.darken;
    await check(_tile(x: 4), 2, ratio: 1);
    await check(_tile(x: 4), 1, ratio: 1);
  });

  test('tile order, paper mode and viewport invalidate a warm selection', () async {
    final presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    addTearDown(presenter.dispose);
    final first = infiniteFrame([
      _tile(color: 0xff0077ff),
      _tile(id: 2, color: 0xffee5533),
    ], selection: _moving(2));
    final before = await _pixels(presenter, first, 1);
    final reversed = [_tile(id: 2), _tile()];
    final moved = infiniteFrame(reversed, selection: _moving(2));
    final after = await _pixels(presenter, moved, 1);
    expect(after, isNot(equals(before)));
    calls.count = 0;
    expect(await _pixels(presenter, moved, 1), after);
    expect(calls.count, 1);
    final dark = infiniteFrame(reversed, selection: _moving(2), paper: darkPaper);
    calls.count = 0;
    await _pixels(presenter, dark, 1);
    expect(calls.count, 2);
    presenter.viewport = const ui.Size.square(32);
    calls.count = 0;
    await _pixels(presenter, dark, 1);
    expect(calls.count, 2);
  });

  test('replayed runs and pixels count toward the floating raster budget', () {
    for (final extra in [(pixels: 1, runs: 0), (pixels: 0, runs: 1)]) {
      final ink = ScreenInk(const ui.Size.square(16), 1, maxPixels: 100, maxRuns: 10);
      ink.chargeReplay((pixels: 100, runs: 10));
      expect(ink.rendered, isTrue);
      expect(() => ink.chargeReplay(extra), throwsA(isA<ScreenInkBudgetExceeded>()));
    }
  });

  test('pressure, drop, erase and teardown release the committed picture', () async {
    final presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    final memory = presenter.embeds.memory;
    final first = infiniteFrame([_tile(color: 0xff0077ff)], selection: _moving(1));
    final moving = infiniteFrame([_tile()], selection: _moving(2));
    await _pixels(presenter, first, 1);
    expect(memory.used, greaterThan(0));
    memory.relieve(hidden: false);
    releaseVisible(presenter);
    expect(memory.used, 0);
    calls.count = 0;
    await _pixels(presenter, moving, 1);
    expect(calls.count, 2);
    presenter.update(infiniteFrame([_tile()]));
    releaseVisible(presenter);
    expect(memory.used, 0);
    await _pixels(presenter, moving, 1);
    expect(memory.used, greaterThan(0));
    presenter.update(infiniteFrame([], selection: _moving(3)));
    releaseVisible(presenter);
    expect(memory.used, 0);
    await _pixels(presenter, first, 1);
    expect(memory.used, greaterThan(0));
    presenter.dispose();
    expect(memory.used, 0);
  });
}
