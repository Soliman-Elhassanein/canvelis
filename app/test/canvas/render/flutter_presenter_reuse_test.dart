import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

const _size = ui.Size(120, 120);
final _zeroBounds = Float32List(4);
Mesh _mixedMesh({required double triX, required double triY}) {
  return Mesh(
    vertices: Float32List.fromList([
      triX, triY,
      triX + 20, triY,
      triX + 20, triY + 20,
      triX, triY + 20,
    ]),
    indices: Uint32List.fromList([0, 1, 2, 0, 2, 3]),
    outlinePoints: Float32List.fromList([
      10, 10,
      30, 10,
      30, 30,
      10, 30,
    ]),
    outlineCounts: Uint32List.fromList([4]),
  );
}

List<StyleRun> _mixedRuns() => [
      StyleRun(
        color: 0xff1565c0,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
      StyleRun(
        color: 0xffc62828,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 6,
        outlineStart: 0,
        outlineCount: 0,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ];

SelectionOut _liftedSelection(BigInt tileId, {BigInt? generation}) => SelectionOut(
      bounds: Float32List.fromList([10, 10, 90, 90]),
      outline: Float32List(0),
      pivot: Float32List.fromList([50, 50]),
      moved: Float32List.fromList([0, 0]),
      scale: 1,
      angle: 0,
      hasInk: true,
      hasEmbed: false,
      lifted: [VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: generation)],
    );

class _CountedTiles extends ListBase<VisibleTile> {
  _CountedTiles(this.tile);
  final VisibleTile tile;
  int reads = 0;

  @override
  int get length => 1;

  @override
  set length(int value) => throw UnsupportedError('fixed');

  @override
  VisibleTile operator [](int index) {
    reads++;
    return tile;
  }

  @override
  void operator []=(int index, VisibleTile value) => throw UnsupportedError('fixed');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('held ink is consumed once and unchanged lists skip presenter and texture reads', () async {
    newCanvas();
    final engine = RustEngine();
    engine.frame(120, 120, 8333);
    pointerDown(id: BigInt.one, x: 20, y: 20, tUs: BigInt.zero);
    pointerMove(id: BigInt.one, x: 60, y: 60, tUs: BigInt.from(1000));
    pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    final first = engine.frame(120, 120, 8333);
    expect(first.tiles.single.changedMesh, isNotNull);
    final clean = engine.frame(120, 120, 8333);
    expect(clean.tiles.single.changedMesh, isNull);
    expect(clean.tiles.single.addedMesh, isNull);
    expect(engine.frame(120, 120, 8333).tiles, same(clean.tiles));

    final texture = VelloTexture(frames: Frames(), core: FakeDirectCore(), transport: FakeInkTransport())
      ..orderAllows = true
      ..viewport = _size;
    await texture.open();
    final direct = DirectVelloTiles(Frames())..texture = texture;
    final presenter = FlutterPresenter(vello: direct, onRetainedAcks: (_) {})..viewport = _size;
    addTearDown(presenter.dispose);
    presenter.update(first);
    final tiles = _CountedTiles(clean.tiles.single);
    final light = infiniteFrame(tiles);
    presenter.update(light);
    tiles.reads = 0;
    presenter.update(light);
    expect(tiles.reads, 0);
    final dark = infiniteFrame(tiles, paper: darkPaper);
    tiles.reads = 0;
    presenter.update(dark);
    expect(tiles.reads, greaterThan(0));
    texture.update(tiles, 1);
    expect(texture.eligible, isTrue);
    tiles.reads = 0;
    texture.update(tiles, 1);
    expect(tiles.reads, 0);
    direct.relieve();
    presenter.update(dark);
    expect(tiles.reads, greaterThan(0));
    expect(await pixelAt(presenter, dark, 40, 40), isNot(darkPaper.paperColor));
  });

  test('writing keeps the committed list while the live stroke moves', () async {
    newCanvas();
    final engine = RustEngine();
    engine.frame(120, 120, 8333);
    final texture = VelloTexture(frames: Frames(), core: FakeDirectCore(), transport: FakeInkTransport())
      ..orderAllows = true
      ..viewport = _size;
    await texture.open();
    final direct = DirectVelloTiles(Frames(), fallback: VelloTiles(Frames(), preferGpu: false))..texture = texture;
    addTearDown(direct.dispose);
    pointerDown(id: BigInt.one, x: 20, y: 20, tUs: BigInt.zero);
    pointerMove(id: BigInt.one, x: 60, y: 60, tUs: BigInt.from(1000));
    pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    direct.update(engine.frame(120, 120, 8333).tiles, 1);
    await pumpEventQueue();
    final clean = engine.frame(120, 120, 8333);
    final committed = _CountedTiles(clean.tiles.single);
    direct.update(committed, 1);
    committed.reads = 0;
    pointerDown(id: BigInt.two, x: 25, y: 25, tUs: BigInt.from(3000));
    for (final x in [45, 65]) {
      pointerMove(id: BigInt.two, x: x.toDouble(), y: 45, tUs: BigInt.from(4000 + x));
      final live = engine.frame(120, 120, 8333);
      expect(live.tiles, same(clean.tiles));
      direct.update(committed, 1, stroke: VisibleTile(
        id: VelloTiles.liveId, transform: live.activeTransform!, changedMesh: live.activeMesh,
        changedStyles: [live.activeStyle!], bounds: _zeroBounds,
      ));
      expect(texture.exactCovering, isTrue);
      expect(committed.reads, 0);
    }
    pointerUp(id: BigInt.two, tUs: BigInt.from(5000));
    final lift = engine.frame(120, 120, 8333);
    expect(lift.tiles.single.changedMesh, isNotNull);
    expect(engine.frame(120, 120, 8333).tiles.single.addedMesh, isNull);
  });

  test('lifted drop with changedMesh always re-records mixed triangle runs without stale pixels', () async {
    final presenter = FlutterPresenter()..viewport = _size;
    addTearDown(presenter.dispose);
    final tileId = BigInt.from(7);
    final initial = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 50, triY: 50),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
        contentGeneration: BigInt.from(1),
      ),
    ]);
    presenter.update(initial);
    expect(await pixelAt(presenter, initial, 60, 60), 0xffc62828);

    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: BigInt.from(1))));

    final dropped = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 80, triY: 80),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(dropped);
    expect(await pixelAt(presenter, dropped, 60, 60), 0xffffffff);
    expect(await pixelAt(presenter, dropped, 90, 90), 0xffc62828);
  });

  test('lifted drop without contentGeneration does not restore lifted picture (F5)', () async {
    final presenter = FlutterPresenter()..viewport = _size;
    addTearDown(presenter.dispose);
    final tileId = BigInt.from(11);
    final initial = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 50, triY: 50),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
      ),
    ]);
    presenter.update(initial);
    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId)));
    final droppedNoMesh = infiniteFrame([
      VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds),
    ]);
    presenter.update(droppedNoMesh);
    expect(await pixelAt(presenter, droppedNoMesh, 20, 20), 0xffffffff);
    expect(await pixelAt(presenter, droppedNoMesh, 60, 60), 0xffffffff);
  });

  test('opt-in retained handoff restores matching generation and rejects stale generation, overlap, paper, trim and dispose', () async {
    final ackLog = <List<RetainedTileAck>>[];
    final presenter = FlutterPresenter(onRetainedAcks: ackLog.add)..viewport = _size;
    final tileId = BigInt.from(13);
    final gen1 = BigInt.from(42);
    final initial = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 50, triY: 50),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
        contentGeneration: gen1,
      ),
    ]);
    presenter.update(initial);
    expect(presenter.debugMeshUpdates, 1);
    expect(presenter.debugLiftedReused, 0);
    expect(ackLog.last, [RetainedTileAck(id: tileId, generation: gen1)]);

    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen1)));
    final retainedDrop = infiniteFrame([
      VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: gen1),
    ]);
    presenter.update(retainedDrop);
    expect(presenter.debugMeshUpdates, 1);
    expect(presenter.debugLiftedReused, 1);
    expect(await pixelAt(presenter, retainedDrop, 60, 60), 0xffc62828);

    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen1)));
    final staleGenDrop = infiniteFrame([
      VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: BigInt.from(99)),
    ]);
    presenter.update(staleGenDrop);
    expect(presenter.debugLiftedReused, 1);
    expect(await pixelAt(presenter, staleGenDrop, 60, 60), 0xffffffff);

    presenter.update(initial);
    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen1)));
    presenter.overlap = HighlighterOverlap.darken;
    presenter.update(retainedDrop);
    expect(presenter.debugLiftedReused, 1);

    presenter.overlap = HighlighterOverlap.blend;
    presenter.update(initial);
    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen1)));
    presenter.update(infiniteFrame(
      [VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: gen1)],
      paper: darkPaper,
    ));
    expect(presenter.debugLiftedReused, 1);

    presenter.update(initial);
    expect(presenter.debugGenerationCount, 1);
    presenter.update(infiniteFrame(const []));
    expect(presenter.debugGenerationCount, 0);
    expect(ackLog.last, isEmpty);

    presenter.update(initial);
    presenter.dispose();
    expect(presenter.debugGenerationCount, 0);
    expect(ackLog.last, isEmpty);
  });

  test('legacy presenter without onRetainedAcks never restores lifted picture even with contentGeneration', () async {
    final presenter = FlutterPresenter()..viewport = _size;
    addTearDown(presenter.dispose);
    final tileId = BigInt.from(17);
    final gen = BigInt.from(77);
    final initial = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 50, triY: 50),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
        contentGeneration: gen,
      ),
    ]);
    presenter.update(initial);
    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen)));
    final dropped = infiniteFrame([
      VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: gen),
    ]);
    presenter.update(dropped);
    expect(presenter.debugLiftedReused, 0);
    expect(await pixelAt(presenter, dropped, 60, 60), 0xffffffff);
  });

  test('VelloTiles protects >64 lifted tiles, keeps lifted geometry after relief and un-acks on overlap change', () async {
    final vello = VelloTiles(Frames(), preferGpu: false);
    final ackLog = <List<RetainedTileAck>>[];
    final presenter = FlutterPresenter(vello: vello, onRetainedAcks: ackLog.add)..viewport = _size;
    addTearDown(presenter.dispose);

    final tiles = [
      for (var i = 0; i < 70; i++)
        VisibleTile(
          base: BigInt.one,
          id: BigInt.from(i + 1),
          transform: unmoved,
          changedMesh: _mixedMesh(triX: 50, triY: 50),
          changedStyles: _mixedRuns(),
          bounds: _zeroBounds,
          contentGeneration: BigInt.from(i + 100),
        ),
    ];
    presenter.update(infiniteFrame(tiles));
    expect(ackLog.last.length, 70);

    presenter.update(infiniteFrame(
      const [],
      selection: SelectionOut(
        bounds: Float32List.fromList([10, 10, 90, 90]),
        outline: Float32List(0),
        pivot: Float32List.fromList([50, 50]),
        moved: Float32List.fromList([0, 0]),
        scale: 1,
        angle: 0,
        hasInk: true,
        hasEmbed: false,
        lifted: [
          for (var i = 0; i < 70; i++)
            VisibleTile(
              base: BigInt.one,
              id: BigInt.from(i + 1),
              transform: unmoved,
              bounds: _zeroBounds,
              contentGeneration: BigInt.from(i + 100),
            ),
        ],
      ),
    ));
    expect(ackLog.last.length, 70);

    vello.relieve();
      expect(vello.inkOf(BigInt.one), isNull);
      expect(ackLog.last.map((ack) => ack.id), unorderedEquals(tiles.map((tile) => tile.id)));

    presenter.update(infiniteFrame(tiles.take(1).toList()));
    expect(ackLog.last.length, 1);
    presenter.overlap = HighlighterOverlap.darken;
    expect(ackLog.last, isEmpty);
  });

  test('DirectVelloTiles keeps fallback ink intact when falling back immediately after retained drop', () async {
    final fallback = VelloTiles(Frames(), preferGpu: false);
    final direct = DirectVelloTiles(Frames(), fallback: fallback);
    final texture = VelloTexture(
      frames: Frames(),
      core: FakeDirectCore(),
      transport: FakeInkTransport(),
    );
    direct.texture = texture;
    await texture.open();

    final ackLog = <List<RetainedTileAck>>[];
    final presenter = FlutterPresenter(vello: direct, onRetainedAcks: ackLog.add)..viewport = _size;
    addTearDown(presenter.dispose);

    final tileId = BigInt.from(21);
    final gen = BigInt.from(501);
    final initial = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: tileId,
        transform: unmoved,
        changedMesh: _mixedMesh(triX: 50, triY: 50),
        changedStyles: _mixedRuns(),
        bounds: _zeroBounds,
        contentGeneration: gen,
      ),
    ]);
    presenter.update(initial);
    expect(ackLog.last, [RetainedTileAck(id: tileId, generation: gen)]);

    presenter.update(infiniteFrame(const [], selection: _liftedSelection(tileId, generation: gen)));
    final retainedDrop = infiniteFrame([
      VisibleTile(base: BigInt.one, id: tileId, transform: unmoved, bounds: _zeroBounds, contentGeneration: gen),
    ]);
    presenter.update(retainedDrop);
    expect(presenter.debugLiftedReused, 1);

    texture.relieve();
    presenter.update(retainedDrop);
    expect(fallback.hasRetainedInk(tileId), isTrue);
    expect(await pixelAt(presenter, retainedDrop, 60, 60), 0xffc62828);
  });

  test('pure translation drop reuses floating image as top layer with zero toImageSync and exact pixels', () async {
    final ackLog = <List<RetainedTileAck>>[];
    final presenter = FlutterPresenter(onRetainedAcks: ackLog.add)..viewport = _size;
    addTearDown(presenter.dispose);

    final bgId = BigInt.from(30);
    final fgId = BigInt.from(31);
    final bgMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([5, 5, 25, 5, 25, 25, 5, 25]),
      outlineCounts: Uint32List.fromList([4]),
    );
    final fgMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([30, 30, 50, 30, 50, 50, 30, 50]),
      outlineCounts: Uint32List.fromList([4]),
    );
    final bgRun = [
      StyleRun(
        color: 0xff1565c0,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ];
    final fgRun = [
      StyleRun(
        color: 0xffc62828,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ];

    Future<int> screenPixel(FrameOut f, int x, int y) async {
      final rec = ui.PictureRecorder();
      presenter.paint(ui.Canvas(rec), f, selectionChrome: false, pixelRatio: 1);
      final pic = rec.endRecording();
      final img = await pic.toImage(_size.width.toInt(), _size.height.toInt());
      final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final off = (y * _size.width.toInt() + x) * 4;
      final px = (data.getUint8(off + 3) << 24) |
          (data.getUint8(off) << 16) |
          (data.getUint8(off + 1) << 8) |
          data.getUint8(off + 2);
      img.dispose();
      pic.dispose();
      return px;
    }

    final fBg = infiniteFrame([
      VisibleTile(
        base: BigInt.one,
        id: bgId,
        transform: unmoved,
        changedMesh: bgMesh,
        changedStyles: bgRun,
        bounds: Float32List.fromList([5, 5, 25, 25]),
        contentGeneration: BigInt.from(1),
      ),
    ]);
    presenter.update(fBg);
    await screenPixel(fBg, 15, 15);
    await screenPixel(fBg, 15, 15);

    final fBoth = infiniteFrame([
      VisibleTile(base: BigInt.one, id: bgId, transform: unmoved, bounds: Float32List.fromList([5, 5, 25, 25]), contentGeneration: BigInt.from(1)),
      VisibleTile(
        base: BigInt.one,
        id: fgId,
        transform: unmoved,
        changedMesh: fgMesh,
        changedStyles: fgRun,
        bounds: Float32List.fromList([30, 30, 50, 50]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(fBoth);
    expect(await screenPixel(fBoth, 40, 40), 0xffc62828);

    final fDrag = infiniteFrame(
      [VisibleTile(base: BigInt.one, id: bgId, transform: unmoved, bounds: Float32List.fromList([5, 5, 25, 25]), contentGeneration: BigInt.from(1))],
      selection: SelectionOut(
        bounds: Float32List.fromList([30, 30, 50, 50]),
        outline: Float32List(0),
        pivot: Float32List.fromList([40, 40]),
        moved: Float32List.fromList([20, 15]),
        scale: 1,
        angle: 0,
        hasInk: true,
        hasEmbed: false,
        lifted: [
          VisibleTile(
            base: BigInt.one,
            id: fgId,
            transform: unmoved,
            bounds: Float32List.fromList([30, 30, 50, 50]),
            contentGeneration: BigInt.from(2),
          ),
        ],
      ),
    );
    presenter.update(fDrag);
    expect(await screenPixel(fDrag, 60, 55), 0xffc62828);

    final fDrop = infiniteFrame([
      VisibleTile(base: BigInt.one, id: bgId, transform: unmoved, bounds: Float32List.fromList([5, 5, 25, 25]), contentGeneration: BigInt.from(1)),
      VisibleTile(
        base: BigInt.one,
        id: fgId,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([50, 45, 70, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(fDrop);
    expect(await screenPixel(fDrop, 60, 55), 0xffc62828);
    expect(await screenPixel(fDrop, 40, 40), 0xffffffff);
    expect(await screenPixel(fDrop, 15, 15), 0xff1565c0);
  });

  test('VelloTexture composites main and floating textures on exact pure drop until merged main settles', () async {
    final core = _HoldDirectCore();
    final transport = FakeInkTransport();
    final texture = VelloTexture(frames: Frames(), core: core, transport: transport)
      ..orderAllows = true
      ..viewport = _size;
    addTearDown(() async => texture.dispose());
    await texture.open();

    final bgMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([5, 5, 25, 5, 25, 25, 5, 25]),
      outlineCounts: Uint32List.fromList([4]),
    );
    final fgMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([30, 30, 50, 30, 50, 50, 30, 50]),
      outlineCounts: Uint32List.fromList([4]),
    );
    final run = [
      StyleRun(
        color: 0xff202020,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ];
    final bgTile = VisibleTile(
      base: BigInt.one,
      id: BigInt.from(1),
      transform: unmoved,
      changedMesh: bgMesh,
      changedStyles: run,
      bounds: Float32List.fromList([5, 5, 25, 25]),
    );
    final fgTile = VisibleTile(
      base: BigInt.one,
      id: BigInt.from(2),
      transform: const Transform(scale: 1, translateX: -40, translateY: -40),
      changedMesh: fgMesh,
      changedStyles: run,
      bounds: Float32List.fromList([30, 30, 50, 50]),
    );

    texture.prepareFloating(ratio: 1);
    await pumpEventQueue();
    texture.show(
      [bgTile],
      1,
      view: 1,
      floating: VelloFloating(
        [fgTile],
        at: const ui.Offset(40, 40),
        angle: 0,
        scale: 1,
        box: const ui.Rect.fromLTRB(-10, -10, 10, 10),
      ),
    );
    await pumpEventQueue();
    texture.show(
      [VisibleTile(base: BigInt.one, id: bgTile.id, transform: unmoved, bounds: bgTile.bounds)],
      1,
      view: 1,
      floating: VelloFloating(
        [VisibleTile(base: BigInt.one, id: fgTile.id, transform: fgTile.transform, bounds: fgTile.bounds)],
        at: const ui.Offset(60, 55),
        angle: 0,
        scale: 1,
        box: const ui.Rect.fromLTRB(-10, -10, 10, 10),
      ),
    );
    await pumpEventQueue();
    expect(texture.covering, isTrue);
    expect(texture.coversFloating, isTrue);

    core.holdNext = true;
    texture.show(
      [
        VisibleTile(base: BigInt.one, id: bgTile.id, transform: unmoved, bounds: bgTile.bounds),
        VisibleTile(
          base: BigInt.one,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 20, translateY: 15),
          bounds: Float32List.fromList([50, 45, 70, 65]),
        ),
      ],
      1,
      view: 1,
      rested: (60, 55, 1, 0, 0, 1),
    );
    expect(texture.covering, isTrue);
    expect(texture.coversFloating, isTrue);
    expect(texture.exactCovering, isFalse);

    core.releaseHeld();
    await pumpEventQueue();
    texture.show(
      [
        VisibleTile(base: BigInt.one, id: bgTile.id, transform: unmoved, bounds: bgTile.bounds),
        VisibleTile(
          base: BigInt.one,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 20, translateY: 15),
          bounds: Float32List.fromList([50, 45, 70, 65]),
        ),
      ],
      1,
      view: 1,
      rested: (60, 55, 1, 0, 0, 1),
    );
    expect(texture.covering, isTrue);
    expect(texture.exactCovering, isTrue);
    expect(texture.coversFloating, isFalse);
  });
}

class _HoldDirectCore extends FakeDirectCore {
  bool holdNext = false;
  final List<void Function()> _held = [];

  @override
  Future<VelloDirectFrame> render(int target, int generation, List<VelloInkTile> changed, List<BigInt> keep,
      VelloPicture picture) async {
    if (holdNext) {
      holdNext = false;
      final done = Completer<void>();
      _held.add(done.complete);
      await done.future;
    }
    return super.render(target, generation, changed, keep, picture);
  }

  void releaseHeld() {
    for (final fn in _held.toList()) {
      fn();
    }
    _held.clear();
  }
}
