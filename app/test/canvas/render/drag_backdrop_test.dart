import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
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

const _small = ui.Size.square(64);

VisibleTile _tile({int id = 1, int? color, double x = 0, ui.Rect box = const ui.Rect.fromLTRB(4, 6, 42, 38)}) => VisibleTile(
  id: BigInt.from(id),
  contentGeneration: BigInt.one,
  bounds: Float32List(4),
  transform: Transform(scale: 1, translateX: x, translateY: 0),
  changedMesh: color == null ? null : rectMesh(box.left, box.top, box.right, box.bottom),
  changedStyles: color == null ? null : [outlineRun(color, highlighter: id == 1)],
);

SelectionOut _drag(double dx, {double angle = 0.15, double scale = 1, double reach = 14, bool highlighter = true}) => SelectionOut(
  outline: Float32List.fromList([8, 8, 36, 8, 36, 36, 8, 36]),
  bounds: Float32List.fromList([8, 8, 36, 36]),
  pivot: Float32List.fromList([22, 22]),
  moved: Float32List.fromList([dx, 0]),
  scale: scale,
  angle: angle,
  hasInk: true,
  hasEmbed: false,
  mesh: rectMesh(-reach, -reach, reach, reach),
  styles: [outlineRun(0xffff9900, highlighter: highlighter)],
);

Future<Uint8List> _pixels(FlutterPresenter presenter, FrameOut frame, double ratio) async {
  presenter.update(frame);
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio);
  final picture = recorder.endRecording();
  final size = presenter.viewport * ratio;
  final image = await picture.toImage(size.width.ceil(), size.height.ceil());
  picture.dispose();
  final data = await image.toByteData();
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = _RasterCalls();
  setUpAll(() => RustLib.init(handler: calls));

  FlutterPresenter make({ui.Size viewport = _small, bool reuse = true}) {
    final presenter = FlutterPresenter()..viewport = viewport;
    if (!reuse) presenter.embeds.memory.relieve(hidden: true);
    return presenter;
  }

  test('box selection redraws the outline without rasterizing unchanged CPU ink', () async {
    final presenter = make(), reference = make(reuse: false);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    SelectionOut box(List<double> outline) => SelectionOut(
      outline: Float32List.fromList(outline),
      bounds: Float32List.fromList([8, 8, 36, 36]),
      pivot: Float32List(0),
      moved: Float32List(0),
      scale: 1,
      angle: 0,
      hasInk: outline.isEmpty,
      hasEmbed: false,
    );

    Future<Uint8List> check(FrameOut frame, int rasters) async {
      calls.count = 0;
      final pixels = await _pixels(presenter, frame, 1.5);
      expect(calls.count, rasters);
      expect(presenter.screenFrame, same(frame));
      expect(pixels, await _pixels(reference, frame, 1.5));
      return pixels;
    }

    final original = await check(infiniteFrame([_tile(color: 0xff0077ff)]), 1);
    final selected = box([]);
    expect(await check(infiniteFrame([_tile()], selection: selected), 0), original);
    final outline = box([8, 8, 36, 8, 36, 36, 8, 36]);
    expect(await check(infiniteFrame([_tile()], selection: outline), 0), isNot(original));
    expect(await check(infiniteFrame([_tile()], selection: selected), 0), original);
    expect(await check(infiniteFrame([_tile(color: 0xffee5533)], selection: selected), 1), isNot(original));
    expect(await check(infiniteFrame([_tile(color: 0xff0077ff)], selection: selected), 1), original);
    expect(await check(infiniteFrame([_tile(x: 4.25)], selection: selected), 1), isNot(original));
    presenter.embeds.memory.relieve(hidden: false);
    await check(infiniteFrame([_tile(x: 4.25)], selection: selected), 1);
  });

  test('a box reuses unchanged ink while application readback tiles are pending', () async {
    final presenter = RendererPolicy.resolve(
      platform: TargetPlatform.linux, isWeb: false, gpuDefine: false, composeDefine: false,
    ).createPresenter(frames: Frames())..viewport = _small;
    final reference = make(reuse: false);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    final box = SelectionOut(
      outline: Float32List.fromList([8, 8, 36, 8, 36, 36, 8, 36]),
      bounds: Float32List.fromList([8, 8, 36, 36]),
      pivot: Float32List(0),
      moved: Float32List(0),
      scale: 1,
      angle: 0,
      hasInk: false,
      hasEmbed: false,
    );
    final first = infiniteFrame([_tile(id: 2, color: 0xff0077ff)]);
    final next = infiniteFrame([_tile(id: 2)], selection: box);
    calls.count = 0;
    final original = _pixels(presenter, first, 1);
    expect(calls.count, 1);
    expect(presenter.vello!.debugPending, greaterThan(0));
    final outlined = _pixels(presenter, next, 1);
    expect(calls.count, 1);
    expect(presenter.screenFrame, same(next));
    expect(await original, await _pixels(reference, first, 1));
    expect(await outlined, await _pixels(reference, next, 1));
    expect(await outlined, isNot(await original));
  });

  test('a drag rasterizes unchanged ink once and matches a full raster after every change', () async {
    final presenter = make(), reference = make(reuse: false);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);

    Future<void> check(String step, List<VisibleTile> tiles, SelectionOut selection, int rasters,
        {double ratio = 1.5, bool dark = false}) async {
      final frame = infiniteFrame(tiles, selection: selection, paper: dark ? darkPaper : lightPaper);
      calls.count = 0;
      final actual = await _pixels(presenter, frame, ratio);
      expect(calls.count, rasters, reason: step);
      expect(actual, await _pixels(reference, frame, ratio), reason: step);
    }

    final kept = [_tile(), _tile(id: 2, x: 9.25)];
    await check('grab', [_tile(color: 0xff0077ff), _tile(id: 2, x: 9.25, color: 0xffee5533)], _drag(0), 3);
    await check('move', kept, _drag(3.4), 1);
    await check('reshape', kept, _drag(3.4, scale: 1.4, angle: -0.3), 1);
    await check('move past the edge', kept, _drag(-20), 1);
    await check('ratio', kept, _drag(4), 3, ratio: 1);
    await check('ratio held', kept, _drag(5), 1, ratio: 1);
    await check('pan', [_tile(), _tile(id: 2, x: 12)], _drag(5), 3);
    await check('order', [_tile(id: 2, x: 12), _tile()], _drag(5), 3);
    await check('order settled after the view mark changes', [_tile(id: 2, x: 12), _tile()], _drag(5), 3);
    await check('order held', [_tile(id: 2, x: 12), _tile()], _drag(6), 1);
    await check('edit', [_tile(id: 2, x: 12, color: 0xff22bb00), _tile()], _drag(6), 3);
    await check('erase', [_tile()], _drag(6), 2);
    await check('paper', [_tile()], _drag(6), 2, dark: true);
    presenter.overlap = reference.overlap = HighlighterOverlap.darken;
    await check('overlap', [_tile()], _drag(6), 2);
    await check('overlap held', [_tile()], _drag(8), 1);
    presenter.viewport = reference.viewport = const ui.Size.square(48);
    await check('viewport', [_tile()], _drag(8), 2);
    presenter.invalidateScreen();
    await check('invalidated', [_tile()], _drag(9), 2);
  });

  test('a replayed background still spends the budget that sends a drag to the rough raster', () async {
    const viewport = ui.Size(1600, 1200);
    final presenter = make(viewport: viewport), reference = make(viewport: viewport, reuse: false);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    final first = infiniteFrame([_tile(id: 2, color: 0xff0077ff, box: ui.Offset.zero & viewport)], selection: _drag(0, reach: 1500, highlighter: false));
    final next = infiniteFrame([_tile(id: 2)], selection: _drag(7, reach: 1500, highlighter: false));
    expect(await _pixels(presenter, first, 1), await _pixels(reference, first, 1));
    calls.count = 0;
    final shown = await _pixels(presenter, next, 1);
    final reused = calls.count;
    calls.count = 0;
    expect(shown, await _pixels(reference, next, 1));
    expect(calls.count - reused, 4);
    expect(reused, greaterThan(1));
    expect(presenter.screenFrame, same(next));
    final small = infiniteFrame([_tile(id: 2)], selection: _drag(7));
    calls.count = 0;
    expect(await _pixels(presenter, small, 1), await _pixels(reference, small, 1));
    expect(calls.count, 1 + 4 + 1);
  });

  test('the background is charged to picture memory and freed on pressure, drop and dispose', () async {
    final presenter = make();
    final memory = presenter.embeds.memory;
    final first = infiniteFrame([_tile(color: 0xff0077ff)], selection: _drag(0));
    final moved = infiniteFrame([_tile()], selection: _drag(2));
    final dropped = infiniteFrame([_tile()]);
    await _pixels(presenter, first, 1);
    final charged = memory.used;
    expect(charged, greaterThan(0));
    await _pixels(presenter, moved, 1);
    expect(memory.used, charged);
    memory.relieve(hidden: false);
    expect(memory.used, presenter.screenUpload.bytes);
    expect(memory.used, greaterThan(0));
    presenter.screenUpload.releaseHeld();
    expect(memory.used, 0);
    calls.count = 0;
    await _pixels(presenter, moved, 1);
    expect(calls.count, 2);
    expect(memory.used, charged);
    presenter.relieve();
    expect(memory.used, 0);
    await _pixels(presenter, moved, 1);
    presenter.update(dropped);
    expect(memory.used, presenter.screenUpload.bytes);
    presenter.screenUpload.releaseHeld();
    expect(memory.used, 0);
    await _pixels(presenter, dropped, 1);
    expect(memory.used, 0);
    await _pixels(presenter, moved, 1);
    expect(memory.used, charged);
    presenter.dispose();
    expect(memory.used, 0);
  });

  test('a background without room in memory is drawn but not kept', () async {
    final memory = PictureMemory(limit: 1);
    final embeds = EmbedImages((_) => null, memory: memory);
    final presenter = FlutterPresenter(embeds: embeds)..viewport = _small;
    final reference = make(reuse: false);
    addTearDown(embeds.dispose);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
    final first = infiniteFrame([_tile(color: 0xff0077ff)], selection: _drag(0));
    expect(await _pixels(presenter, first, 1), await _pixels(reference, first, 1));
    expect(memory.used, presenter.screenUpload.bytes);
    presenter.screenUpload.releaseHeld();
    expect(memory.used, 0);
    calls.count = 0;
    await _pixels(presenter, infiniteFrame([_tile()], selection: _drag(2)), 1);
    expect(calls.count, 2);
  });
}
