import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _RasterCalls extends BaseHandler {
  int count = 0;
  int lastRuns = 0;

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final result = super.executeSync(task);
    if (task.constMeta.debugName == 'vello_screen_runs') {
      count++;
      if (result is Uint32List) lastRuns = result.length ~/ 4;
    }
    return result;
  }
}

VisibleTile _tile(int id, {int? color, double x = 0, int generation = 1, bool highlighter = false}) => VisibleTile(
  id: BigInt.from(id),
  contentGeneration: BigInt.from(generation),
  bounds: Float32List(4),
  transform: Transform(scale: 1, translateX: x, translateY: 0),
  changedMesh: color == null ? null : rectMesh(4, 6, 32, 38),
  changedStyles: color == null ? null : [outlineRun(color, highlighter: highlighter)],
);

SelectionOut _selection({double edge = 8, bool moving = false, List<VisibleTile>? lifted}) => SelectionOut(
  outline: Float32List.fromList([edge, 8, 36, 8, 36, 36, edge, 36]),
  bounds: Float32List.fromList([edge, 8, 36, 36]),
  pivot: moving ? Float32List.fromList([22, 22]) : Float32List(0),
  moved: moving ? Float32List.fromList([6, 0]) : Float32List(0),
  scale: 1,
  angle: 0,
  hasInk: true,
  hasEmbed: false,
  lifted: lifted,
);

Future<Uint8List> _pixels(FlutterPresenter presenter, FrameOut frame, double ratio, bool chrome) async {
  presenter.update(frame);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..scale(ratio);
  presenter.paint(canvas, frame, pixelRatio: ratio, selectionChrome: chrome);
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
  late FlutterPresenter presenter;
  late FlutterPresenter reference;
  setUp(() {
    presenter = FlutterPresenter()..viewport = const ui.Size.square(64);
    reference = FlutterPresenter()..viewport = presenter.viewport;
    reference.embeds.memory.relieve(hidden: true);
    addTearDown(presenter.dispose);
    addTearDown(reference.dispose);
  });

  Future<Uint8List> check(FrameOut frame, int expected, {double ratio = 1, bool chrome = true}) async {
    calls.count = 0;
    final actual = await _pixels(presenter, frame, ratio, chrome);
    expect(calls.count, expected);
    expect(actual, await _pixels(reference, frame, ratio, chrome));
    return actual;
  }

  for (final solid in [false, true]) {
    test('native picture budget follows emitted quads with solid rows = $solid', () {
      final memory = PictureMemory(limit: solid ? 8192 : 8 << 20);
      final embeds = EmbedImages((_) => null, memory: memory);
      addTearDown(embeds.dispose);
      final view = FlutterPresenter(embeds: embeds)..viewport = const ui.Size.square(1024);
      addTearDown(view.dispose);
      final stripes = solid ? 1 : 100;
      calls.count = 0;
      void draw({required bool first}) {
        final frame = infiniteFrame([
          for (var i = 0; i < stripes; i++)
            VisibleTile(
              id: BigInt.from(i + 1),
              contentGeneration: BigInt.one,
              bounds: Float32List(4),
              transform: Transform(scale: 1, translateX: 2.0 * i, translateY: 0),
              changedMesh: first ? rectMesh(1, 1, 2, 1001) : null,
              changedStyles: first ? [outlineRun(0xff0066ff)] : null,
            ),
        ]);
        view.update(frame);
        final recorder = ui.PictureRecorder();
        view.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
        recorder.endRecording().dispose();
      }

      draw(first: true);
      expect(calls.lastRuns, solid ? 1000 : 100000);
      final shown = view.screenUpload.bytes;
      expect(shown, greaterThan((solid ? 1 : 100000) * 124));
      expect(memory.used, shown + (solid ? 64 : 0));
      draw(first: false);
      expect(calls.count, solid ? 1 : 2);
      expect(memory.used, shown + (solid ? 64 : 0));
      view.screenUpload.releaseHeld();
      expect(memory.used, solid ? shown + 64 : 0);
      memory.relieve(hidden: false);
      expect(memory.used, 0);
    });
  }

  test('two lifted highlighter batches leave no single batch memo', () async {
    await check(infiniteFrame([
      _tile(1, color: 0xff0066ff),
      _tile(2, color: 0xff00ff00, highlighter: true),
      _tile(3, color: 0xffff0000, highlighter: true),
    ]), 3);
    final lift = _selection(moving: true, lifted: [_tile(2), _tile(3)]);
    await check(infiniteFrame([_tile(1)], selection: lift), 3);
    expect(presenter.embeds.memory.used, presenter.screenUpload.bytes + 64);
  });

  test('box replays only committed ink and rebuilds on lift and release', () async {
    List<VisibleTile> batch([int? color]) => [for (var i = 1; i <= 84; i++) _tile(i, color: color)];
    final cold = await check(infiniteFrame([...batch(0xff0066ff), _tile(85, color: 0xffcc4400)]), 1);
    final tiles = [...batch(), _tile(85)];
    final box = infiniteFrame(tiles, selection: _selection());
    final outlined = await check(box, 0);
    expect(outlined, isNot(equals(cold)));
    expect(await check(infiniteFrame(tiles, selection: _selection(edge: 15)), 0), isNot(equals(outlined)));
    expect(await check(box, 0, chrome: false), cold);
    final lift = _selection(moving: true, lifted: [_tile(85)]);
    await check(infiniteFrame(batch(0xff22bb00), selection: lift), 2);
    await check(infiniteFrame(batch(), selection: _selection(moving: true)), 0);
    final released = await check(infiniteFrame(batch(0xffdd0033), selection: _selection()), 1);
    final rest = await check(infiniteFrame(batch()), 0);
    expect(rest, isNot(equals(released)));
    expect(rest, isNot(equals(cold)));
  });

  test('same generation replacement, order, transform, view and pressure invalidate the picture', () async {
    final memory = presenter.embeds.memory;
    final first = await check(infiniteFrame([_tile(1, color: 0xff112233), _tile(2, color: 0xff445566)]), 1);
    final changed = await check(infiniteFrame([_tile(1), _tile(2, color: 0xff33cc00)]), 1);
    expect(changed, isNot(equals(first)));
    await check(infiniteFrame([_tile(2), _tile(1)]), 1);
    final shifted = [_tile(2), _tile(1, x: 5)];
    await check(infiniteFrame(shifted), 1);
    final dark = infiniteFrame(shifted, paper: darkPaper);
    await check(dark, 1);
    await check(dark, 1, ratio: 1.5);
    presenter.viewport = reference.viewport = const ui.Size.square(48);
    await check(dark, 1, ratio: 1.5);
    presenter.overlap = reference.overlap = HighlighterOverlap.darken;
    await check(dark, 1, ratio: 1.5);
    await check(dark, 0, ratio: 1.5);
    expect(memory.used, greaterThan(0));
    memory.relieve(hidden: false);
    expect(memory.used, presenter.screenUpload.bytes);
    expect(memory.used, greaterThan(0));
    presenter.screenUpload.releaseHeld();
    expect(memory.used, 0);
    await check(dark, 1, ratio: 1.5);
    presenter.invalidateScreen();
    expect(memory.used, 0);
    await check(dark, 1);
    presenter.update(infiniteFrame([]));
    expect(memory.used, presenter.screenUpload.bytes);
    presenter.screenUpload.releaseHeld();
    expect(memory.used, 0);
  });

  test('moving the camera bypasses recording and a missing generation cannot replay', () async {
    final memory = presenter.embeds.memory;
    await check(infiniteFrame([_tile(1, color: 0xff0055ff)]), 1);
    for (final x in [2.0, 4.0]) {
      await check(infiniteFrame([_tile(1, x: x)]), 1);
      expect(memory.used, 0);
    }
    final stopped = infiniteFrame([_tile(1, x: 4)]);
    final ink = await check(stopped, 1);
    expect(await check(stopped, 0), ink);
    final missing = infiniteFrame([_tile(1, x: 4, generation: 2)]);
    expect(await check(missing, 0), isNot(equals(ink)));
    expect(memory.used, 0);
    await check(infiniteFrame([_tile(1, x: 4, generation: 2, color: 0xff0055ff)]), 1);
    expect(await check(missing, 0), ink);
  });
}
