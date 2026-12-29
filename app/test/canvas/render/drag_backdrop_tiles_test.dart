import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _RasterCalls extends BaseHandler {
  int count = 0;

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    if (task.constMeta.debugName == 'vello_screen_runs') count++;
    return super.executeSync(task);
  }
}

class _HeldRasterizer implements VelloRasterizer {
  static const _bridge = BridgeRasterizer(preferGpu: false);
  final _waiting = <int, List<Completer<void>>>{};

  @override
  Future<VelloResult?> raster(VelloRequest request) async {
    final gate = Completer<void>();
    _waiting.putIfAbsent(request.color, () => []).add(gate);
    await gate.future;
    return _bridge.raster(request);
  }

  void finish(int color) => _waiting.remove(color)?.forEach((gate) => gate.complete());

  void finishAll() => _waiting.keys.toList().forEach(finish);
}

class _Pair {
  _Pair({this.viewport = const ui.Size.square(96)});

  final ui.Size viewport;
  final _rasterizers = [_HeldRasterizer(), _HeldRasterizer()];
  late final _presenters = [
    for (final rasterizer in _rasterizers)
      FlutterPresenter(
        vello: VelloTiles(Frames(), preferGpu: false, rasterizer: rasterizer, maxActive: 16, settleDelay: const Duration(milliseconds: 400)),
        onRetainedAcks: (_) {},
      )..viewport = viewport,
  ];

  FlutterPresenter get reusing => _presenters.first;
  FlutterPresenter get fresh => _presenters.last;
  VelloTiles get tiles => reusing.vello!;
  int get held => reusing.embeds.memory.used - tiles.bytes;

  Future<void> check(String step, FrameOut frame, {required int rasters}) async {
    _calls.count = 0;
    final actual = await _image(_paint(reusing, frame), viewport);
    expect(_calls.count, rasters, reason: step);
    fresh.invalidateScreen();
    expect(actual, await _image(_paint(fresh, frame), viewport), reason: step);
    expect([for (final tile in frame.tiles) tiles.canPaint(tile, 1)],
        [for (final tile in frame.tiles) fresh.vello!.canPaint(tile, 1)], reason: step);
  }

  Future<void> finish(int ready, [int? color]) async {
    for (final rasterizer in _rasterizers) {
      color == null ? rasterizer.finishAll() : rasterizer.finish(color);
    }
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (_presenters.any((presenter) => presenter.vello!.ready != ready)) {
      if (DateTime.now().isAfter(end)) fail('$ready tiles never became ready: ${tiles.ready}');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  void dispose() {
    for (final presenter in _presenters) {
      presenter.dispose();
    }
    for (final rasterizer in _rasterizers) {
      rasterizer.finishAll();
    }
  }
}

final _calls = _RasterCalls();

ui.Picture _paint(FlutterPresenter presenter, FrameOut frame) {
  presenter.update(frame);
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
  return recorder.endRecording();
}

Future<Uint8List> _image(ui.Picture picture, ui.Size size) async {
  final image = await picture.toImage(size.width.ceil(), size.height.ceil());
  picture.dispose();
  final data = await image.toByteData();
  image.dispose();
  return data!.buffer.asUint8List();
}

VisibleTile _tile(int id, {int? color, int generation = 1, double scale = 1, ui.Rect? box}) {
  final area = box ?? const ui.Rect.fromLTRB(3.3, 6.2, 31.7, 58.6);
  return VisibleTile(
    id: BigInt.from(id),
    contentGeneration: BigInt.from(generation),
    bounds: Float32List(4),
    transform: Transform(scale: scale, translateX: box == null ? id * 11.25 : 0, translateY: 0.5),
    changedMesh: color == null ? null : rectMesh(area.left, area.top, area.right, area.bottom),
    changedStyles: color == null ? null : [outlineRun(color)],
  );
}

SelectionOut _drag(double dx, {double reach = 14}) => SelectionOut(
  outline: Float32List(0),
  bounds: Float32List.fromList([8, 8, 36, 36]),
  pivot: Float32List.fromList([22, 22]),
  moved: Float32List.fromList([dx, 0]),
  scale: 1,
  angle: 0.15,
  hasInk: true,
  hasEmbed: false,
  mesh: rectMesh(-reach, -reach, reach, reach),
  styles: [outlineRun(0xffff9900)],
);

const _red = 0xffcc2211, _green = 0xff11aa33, _blue = 0xff2244dd, _teal = 0xff118888, _violet = 0xff8822cc, _black = 0xff111111;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init(handler: _calls));

  test('box selection reuses mixed pending runs and recovers after pressure', () async {
    final pair = _Pair();
    addTearDown(pair.dispose);
    FrameOut box(bool released) => infiniteFrame([_tile(1), _tile(2), _tile(3)], selection: SelectionOut(
      outline: released ? Float32List(0) : Float32List.fromList([8, 8, 36, 8, 36, 36, 8, 36]),
      bounds: Float32List.fromList([8, 8, 36, 36]),
      pivot: Float32List(0),
      moved: Float32List(0),
      scale: 1,
      angle: 0,
      hasInk: released,
      hasEmbed: false,
    ));
    await pair.check('initial', infiniteFrame([
      _tile(1, color: _red), _tile(2, color: _green), _tile(3, color: _blue),
    ]), rasters: 1);
    await pair.finish(1, _green);
    await pair.check('ready center', box(false), rasters: 2);
    await pair.check('release', box(true), rasters: 0);
    expect(pair.held, greaterThan(0));
    pair.reusing.embeds.memory.relieve(hidden: false);
    expect(pair.held, 0);
    await pair.check('recover', box(false), rasters: 2);
    await pair.check('release after pressure', box(true), rasters: 0);
    await pair.finish(3);
    await pair.check('ready', box(true), rasters: 0);
    expect(pair.held, 0);
  });

  test('a drag reuses each run of pending tiles until its readiness or content changes', () async {
    final pair = _Pair();
    addTearDown(pair.dispose);
    var x = 0.0;
    FrameOut drag(List<VisibleTile> tiles) => infiniteFrame(tiles, selection: _drag(x += 1.3));
    List<VisibleTile> still({int second = 1, int last = 1}) =>
        [_tile(1), _tile(2, generation: second), _tile(3), _tile(4, generation: last)];

    await pair.check('grab', drag([_tile(1, color: _red), _tile(2, color: _green), _tile(3, color: _blue), _tile(4, color: _teal)]), rasters: 2);
    await pair.check('move over pending tiles', drag(still()), rasters: 1);
    expect(pair.held, greaterThan(0));
    await pair.finish(1, _green);
    await pair.check('a ready tile splits the run', drag(still()), rasters: 3);
    await pair.check('move over both runs', drag(still()), rasters: 1);
    await pair.check('an edit redraws only its run',
        drag([_tile(1), _tile(2), _tile(3), _tile(4, color: _violet, generation: 2)]), rasters: 2);
    await pair.check('move after the edit', drag(still(last: 2)), rasters: 1);
    await pair.check('unchanged ink sent again',
        drag([_tile(1, color: _red), _tile(2), _tile(3), _tile(4, generation: 2)]), rasters: 2);
    final both = pair.held;
    await pair.finish(2, _red);
    await pair.check('a ready run is let go', drag(still(last: 2)), rasters: 1);
    expect(pair.held, inExclusiveRange(0, both));
    await pair.finish(4);
    await pair.check('every tile is ready', drag(still(last: 2)), rasters: 1);
    expect(pair.held, 0);
    await pair.check('a replaced tile is pending again',
        drag([_tile(1), _tile(2, color: _black, generation: 2), _tile(3), _tile(4, generation: 2)]), rasters: 2);
    await pair.check('move over the replaced tile', drag(still(second: 2, last: 2)), rasters: 1);
    await pair.check('a tile removed from the end', drag(still(second: 2, last: 2).sublist(0, 3)), rasters: 1);
    await pair.check('drop', infiniteFrame(still(second: 2).sublist(0, 3)), rasters: 1);
    expect(pair.held, 0);
  });

  test('a stretched tile is never kept and joins the pending run once the zoom settles', () async {
    final pair = _Pair();
    addTearDown(pair.dispose);
    await pair.check('grab', infiniteFrame([_tile(1, color: _red), _tile(2, color: _green)], selection: _drag(0)), rasters: 2);
    await pair.finish(1, _green);
    final zoomed = [_tile(1, scale: 1.25), _tile(2, scale: 1.25)];
    await pair.check('zoom', infiniteFrame(zoomed, selection: _drag(1)), rasters: 2);
    expect(pair.tiles.moving, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(pair.tiles.moving, isFalse);
    await pair.check('settled', infiniteFrame(zoomed, selection: _drag(2)), rasters: 2);
    await pair.check('move', infiniteFrame(zoomed, selection: _drag(3)), rasters: 1);
  });

  test('pressure drops the pending runs and evicted tiles are drawn again', () async {
    final pair = _Pair();
    addTearDown(pair.dispose);
    final still = [_tile(1), _tile(2)];
    await pair.check('grab', infiniteFrame([_tile(1, color: _red), _tile(2, color: _green)], selection: _drag(0)), rasters: 2);
    pair.reusing.embeds.memory.relieve(hidden: false);
    expect(pair.held, 0);
    await pair.check('after pressure', infiniteFrame(still, selection: _drag(1)), rasters: 2);
    await pair.finish(2);
    await pair.check('ready', infiniteFrame(still, selection: _drag(2)), rasters: 1);
    for (final presenter in [pair.reusing, pair.fresh]) {
      presenter.vello!.letGo(Kept.shown, presenter.vello!.bytes);
    }
    await pair.check('evicted', infiniteFrame(still, selection: _drag(3)), rasters: 2);
    await pair.check('move', infiniteFrame(still, selection: _drag(4)), rasters: 1);
  });

  test('a replayed pending run spends the budget and the rough raster stays exact to a fresh one', () async {
    const viewport = ui.Size(1600, 1200);
    final pair = _Pair(viewport: viewport);
    addTearDown(pair.dispose);
    final first = _tile(1, color: _red, box: ui.Offset.zero & viewport);
    final next = _tile(1, box: ui.Offset.zero & viewport);
    Future<int> rasters(FlutterPresenter presenter, FrameOut frame) async {
      _calls.count = 0;
      _paint(presenter, frame).dispose();
      return _calls.count;
    }

    await rasters(pair.reusing, infiniteFrame([first], selection: _drag(0, reach: 1500)));
    await rasters(pair.fresh, infiniteFrame([first], selection: _drag(0, reach: 1500)));
    final frame = infiniteFrame([next], selection: _drag(7, reach: 1500));
    final reused = await rasters(pair.reusing, frame);
    pair.fresh.invalidateScreen();
    expect(await rasters(pair.fresh, frame) - reused, 4);
    expect(reused, greaterThan(1));
    await pair.check('rough', frame, rasters: reused);
  });

  for (final (name, define) in [('readback', 'off'), ('direct without a GPU texture', null)]) {
    test('the presenter the app creates reuses pending ink with $name tiles', () async {
      final presenter = RendererPolicy.resolve(
        platform: TargetPlatform.linux, isWeb: false, directDefine: define, gpuDefine: false,
      ).createPresenter(frames: Frames())..viewport = const ui.Size.square(96);
      addTearDown(presenter.dispose);
      _paint(presenter, infiniteFrame([_tile(1, color: _red), _tile(2, color: _green)], selection: _drag(0))).dispose();
      final still = infiniteFrame([_tile(1), _tile(2)], selection: _drag(3));
      _calls.count = 0;
      final reused = _paint(presenter, still);
      expect(still.tiles.any((tile) => presenter.vello!.canPaint(tile, 1)), isFalse);
      expect(_calls.count, 1);
      presenter.invalidateScreen();
      final fresh = _paint(presenter, still);
      expect(_calls.count, 3);
      const size = ui.Size.square(96);
      expect(await _image(reused, size), await _image(fresh, size));
    });
  }
}
