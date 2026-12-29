import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../support/render_frames.dart' show infinite, square, styled, tile;

class _Covered extends VelloTiles {
  _Covered(PictureMemory memory) : super(Frames(), memory: memory);

  @override
  bool get coversCommittedWithTexture => true;

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) => tile.id != VelloTiles.liveId;

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) => true;

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {}
}

FrameOut _stroke(List<double> tail, {int color = 0xff2665ae, double dx = 0, double width = 4}) {
  final strips = [for (var x = 0.25; x < 140; x += 3) x];
  final mesh = Mesh(
    vertices: Float32List(0),
    indices: Uint32List(0),
    outlinePoints: Float32List.fromList([
      for (final x in strips) ...[x, -2, x + 1, -2, x + 1, 108, x, 108],
      3, 100, 30, 119 - width / 2, ...tail, 30, 119 + width / 2, 3, 104,
    ]),
    outlineCounts: Uint32List.fromList([...List.filled(strips.length, 4), 4 + tail.length ~/ 2]),
  );
  return FrameOut(
    tiles: [tile(1, mesh: square(2, 2, 4, 4))],
    activeMesh: mesh,
    activeStyle: styled(mesh, color),
    activeTransform: Transform(scale: 1, translateX: dx, translateY: 0),
    infinitePaper: lightPaper,
    spaceKind: SpaceKind.infinite,
    floatingEmbeds: const [],
    pinnedEmbeds: const [],
    pages: const [],
    activePageIndex: 0,
    pageCount: 0,
  );
}

Future<Uint8List> _pixels(FlutterPresenter presenter, FrameOut frame, double ratio) async {
  presenter
    ..pixelRatio = ratio
    ..viewport = const ui.Size.square(144)
    ..update(frame);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..scale(ratio)
    ..clipRect(const ui.Rect.fromLTRB(3, 1, 137, 143));
  presenter.paintScreen(canvas, frame, pixelRatio: ratio, deviceAligned: true);
  if (presenter.leftAbove) presenter.paintAbove(canvas);
  final picture = recorder.endRecording();
  final image = await picture.toImage(180, 180);
  picture.dispose();
  final data = await image.toByteData();
  image.dispose();
  return Uint8List.sublistView(data!);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('pressure, prediction, cancel and lift match full recording from the stroke engine', () async {
    newCanvas();
    setPenStyle(color: 0xff345abc, widthPx: 1.5);
    setSmoothing(strength: 0);
    setPrediction(on_: true);
    addTearDown(() => setPrediction(on_: false));
    final kept = FlutterPresenter(vello: _Covered(PictureMemory()), reuseLiveBands: true);
    final full = FlutterPresenter(vello: _Covered(PictureMemory()), reuseLiveBands: false);
    addTearDown(kept.dispose);
    addTearDown(full.dispose);
    FrameOut next() => frame(width: 144, height: 144, frameIntervalUs: BigInt.from(8333));
    next();
    pointerDown(id: BigInt.one, x: 5, y: 5, tUs: BigInt.zero);
    pointerMove(id: BigInt.one, x: 55, y: 5, tUs: BigInt.from(1000));
    pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    Future<void> compare() async {
      invalidateTiles();
      final out = next();
      expect(out.tiles, isNotEmpty);
      final expected = await _pixels(full, out, 1);
      expect(listEquals(await _pixels(kept, out, 1), expected), isTrue);
    }

    for (final cancel in [true, false]) {
      final id = cancel ? BigInt.two : BigInt.from(3);
      final start = cancel ? 10000 : 1000000;
      pointerDown(id: id, x: 5, y: 8, pressure: 0.6, tUs: BigInt.from(start));
      await compare();
      for (var i = 1; i <= 39; i++) {
        pointerMove(id: id, x: 5 + 3.25 * i, y: i.isOdd ? 132 : 8,
            pressure: i % 3 == 0 ? 0.3 : 0.9, tUs: BigInt.from(start + i * 8333));
        if (i >= 37) await compare();
      }
      expect(kept.liveBandBytes, greaterThan(0));
      if (cancel) {
        cancelStroke();
      } else {
        pointerUp(id: id, tUs: BigInt.from(start + 40 * 8333));
      }
      await compare();
      expect(kept.liveBandBytes, 0);
    }
  });

  test('refused band memory draws every run without retaining pictures', () async {
    final kept = FlutterPresenter(vello: _Covered(PictureMemory(limit: 1)), reuseLiveBands: true);
    final full = FlutterPresenter(vello: _Covered(PictureMemory()), reuseLiveBands: false);
    addTearDown(kept.dispose);
    addTearDown(full.dispose);
    final frame = _stroke([55, 109, 58, 114]);
    final expected = await _pixels(full, frame, 1);
    expect(listEquals(await _pixels(kept, frame, 1), expected), isTrue);
    expect(kept.liveBandBytes, 0);
  });

  test('live bands keep exact coverage across turns, tail replacement, clipping and release', () async {
    final memory = PictureMemory();
    final kept = FlutterPresenter(vello: _Covered(memory), reuseLiveBands: true);
    final full = FlutterPresenter(vello: _Covered(PictureMemory()), reuseLiveBands: false);
    addTearDown(kept.dispose);
    addTearDown(full.dispose);
    Future<void> compare(FrameOut frame, {double ratio = 1}) async {
      final expected = await _pixels(full, frame, ratio);
      final actual = await _pixels(kept, frame, ratio);
      expect(listEquals(actual, expected), isTrue);
      expect(kept.lastInkPath, full.lastInkPath);
      expect(kept.screenFrame, same(frame));
    }

    final start = _stroke([55, 109, 58, 114]);
    await compare(start);
    expect(kept.liveBandBytes, greaterThan(0));
    expect(kept.reusedLiveRuns, 0);
    await compare(_stroke([55, 109, 90, 139, 93, 135, 58, 114]));
    expect(kept.reusedLiveRuns, greaterThan(0));
    await compare(_stroke([55, 109, 38, 103, 42, 98, 58, 114]));
    expect(kept.reusedLiveRuns, greaterThan(0));
    await compare(_stroke([55, 109, 38, 103, 42, 98, 58, 114], width: 12));
    expect(kept.reusedLiveRuns, greaterThan(0));
    await compare(_stroke([55, 109, 58, 114], color: 0x802665ae));
    expect(kept.reusedLiveRuns, 0);
    await compare(_stroke([55, 109, 58, 114], color: 0x802665ae));
    expect(kept.reusedLiveRuns, greaterThan(0));
    await compare(_stroke([55, 109, 160, 150, 58, 114], color: 0x802665ae, dx: -3.5), ratio: 1.25);
    memory.relieve(hidden: true);
    expect(kept.liveBandBytes, 0);
    await compare(start);
    expect(kept.liveBandBytes, 0);
    memory.resume();
    await compare(start);
    kept.invalidateScreen();
    expect(kept.liveBandBytes, 0);
    for (final end in [infinite([tile(1, mesh: start.activeMesh)]), infinite(const [])]) {
      await compare(start);
      expect(kept.liveBandBytes, greaterThan(0));
      await compare(end);
      expect(kept.liveBandBytes, 0);
    }
  });
}
