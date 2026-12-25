import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/widgets.dart' as w show ClipRect, IgnorePointer, Texture, Transform;
import 'package:flutter_test/flutter_test.dart';

import 'support/frames.dart';

const _size = ui.Size(120, 120);
const _id = Transform(scale: 1, translateX: 0, translateY: 0);
final _lightPaper = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0xffffffff,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 20,
  lineColor: 0xffd0d0d0,
  imageAssetId: null,
  imageCoverFit: false,
);
final _darkPaper = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0xff111111,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 20,
  lineColor: 0xff333333,
  imageAssetId: null,
  imageCoverFit: false,
);

Mesh _rectMesh(double x0, double y0, double x1, double y1) => Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([x0, y0, x1, y0, x1, y1, x0, y1]),
      outlineCounts: Uint32List.fromList([4]),
    );

List<StyleRun> _penRun(int color) => [
      StyleRun(
        color: color,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ];

FrameOut _frame(List<VisibleTile> tiles, {SelectionOut? selection, PaperSpecOut? paper}) => FrameOut(
      mark: markOf(tiles),
      floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: tiles,
      activeMesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0),
      ),
      activeStyle: null,
      activeTransform: null,
      selection: selection,
      infinitePaper: paper ?? _lightPaper,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

Future<int> _screenPixel(
  TilePictures presenter,
  FrameOut frame,
  int x,
  int y, {
  double ratio = 1,
  ui.Size size = _size,
}) async {
  final rec = ui.PictureRecorder();
  presenter.paint(ui.Canvas(rec)..scale(ratio), frame, selectionChrome: false, pixelRatio: ratio);
  final pic = rec.endRecording();
  final img = await pic.toImage((size.width * ratio).round(), (size.height * ratio).round());
  final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final pxX = (x * ratio).round();
  final pxY = (y * ratio).round();
  final off = (pxY * img.width + pxX) * 4;
  final px = (data.getUint8(off + 3) << 24) |
      (data.getUint8(off) << 16) |
      (data.getUint8(off + 1) << 8) |
      data.getUint8(off + 2);
  img.dispose();
  pic.dispose();
  return px;
}

Future<(TilePictures, VisibleTile, VisibleTile)> _primeLiftedPair({
  double fgX0 = 30,
  double fgY0 = 30,
  double fgX1 = 50,
  double fgY1 = 50,
}) async {
  final presenter = TilePictures(onRetainedAcks: (_) {})..viewport = _size;
  final bgTile = VisibleTile(
    base: BigInt.one,
    id: BigInt.from(30),
    transform: _id,
    changedMesh: _rectMesh(5, 5, 25, 25),
    changedStyles: _penRun(0xff1565c0),
    bounds: Float32List.fromList([5, 5, 25, 25]),
    contentGeneration: BigInt.from(1),
  );
  final fgTile = VisibleTile(
    base: BigInt.one,
    id: BigInt.from(31),
    transform: _id,
    changedMesh: _rectMesh(fgX0, fgY0, fgX1, fgY1),
    changedStyles: _penRun(0xffc62828),
    bounds: Float32List.fromList([fgX0, fgY0, fgX1, fgY1]),
    contentGeneration: BigInt.from(2),
  );
  final fBg = _frame([bgTile]);
  presenter.update(fBg);
  await _screenPixel(presenter, fBg, 15, 15);
  await _screenPixel(presenter, fBg, 15, 15);

  final bgRef = VisibleTile(base: BigInt.one, id: bgTile.id, transform: _id, bounds: bgTile.bounds, contentGeneration: BigInt.from(1));
  final fBoth = _frame([bgRef, fgTile]);
  presenter.update(fBoth);
  await _screenPixel(presenter, fBoth, (fgX0 + 5).round(), (fgY0 + 5).round());

  final fgRef = VisibleTile(base: BigInt.one, id: fgTile.id, transform: _id, bounds: fgTile.bounds, contentGeneration: BigInt.from(2));
  return (presenter, bgRef, fgRef);
}

SelectionOut _dragSelection(
  VisibleTile fgRef, {
  double px = 40,
  double py = 40,
  double dx = 20,
  double dy = 15,
  bool lift = true,
  List<double>? bounds,
}) =>
    SelectionOut(
      bounds: Float32List.fromList(bounds ?? [30, 30, 50, 50]),
      outline: Float32List(0),
      pivot: Float32List.fromList([px, py]),
      moved: Float32List.fromList([dx, dy]),
      scale: 1,
      angle: 0,
      hasInk: true,
      hasEmbed: false,
      lifted: lift ? [fgRef] : null,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('release handoff rejects overlap or darkPaper change between image creation and release', () async {
    final (presenter, bgRef, fgRef) = await _primeLiftedPair();
    addTearDown(presenter.dispose);

    final fDrag = _frame([bgRef], selection: _dragSelection(fgRef));
    presenter.update(fDrag);
    expect(await _screenPixel(presenter, fDrag, 60, 55), 0xffc62828);

    presenter.overlap = HighlighterOverlap.darken;
    final fDrop = _frame([
      bgRef,
      VisibleTile(
        base: BigInt.one,
        id: fgRef.id,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([50, 45, 70, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(fDrop);
    expect(presenter.debugLiftedReused, 0);

    final (presenter2, bg2, fg2) = await _primeLiftedPair();
    addTearDown(presenter2.dispose);
    final fDrag2 = _frame([bg2], selection: _dragSelection(fg2));
    presenter2.update(fDrag2);
    expect(await _screenPixel(presenter2, fDrag2, 60, 55), 0xffc62828);

    final fDropDark = _frame(
      [
        bg2,
        VisibleTile(
          base: BigInt.one,
          id: fg2.id,
          transform: const Transform(scale: 1, translateX: 20, translateY: 15),
          bounds: Float32List.fromList([50, 45, 70, 65]),
          contentGeneration: BigInt.from(2),
        ),
      ],
      paper: _darkPaper,
    );
    presenter2.update(fDropDark);
    expect(presenter2.debugLiftedReused, 0);
  });

  test('release handoff rejects pivot mismatch, viewport/pixelRatio change, clipping, and fractional translation', () async {
    final (pPivot, bgP, fgP) = await _primeLiftedPair();
    addTearDown(pPivot.dispose);
    pPivot.update(_frame([bgP], selection: _dragSelection(fgP, px: 40, py: 40, lift: true)));
    final shiftedPivotDrag = _frame([bgP], selection: _dragSelection(fgP, px: 45, py: 40, lift: false));
    pPivot.update(shiftedPivotDrag);
    await _screenPixel(pPivot, shiftedPivotDrag, 60, 55);
    final dropP = _frame([
      bgP,
      VisibleTile(
        base: BigInt.one,
        id: fgP.id,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([50, 45, 70, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    pPivot.update(dropP);
      expect(await _screenPixel(pPivot, dropP, 60, 55), 0xffc62828);

    final (pRatio, bgR, fgR) = await _primeLiftedPair();
    addTearDown(pRatio.dispose);
    final dragR = _frame([bgR], selection: _dragSelection(fgR));
    pRatio.update(dragR);
    await _screenPixel(pRatio, dragR, 60, 55, ratio: 1);
    final dropR = _frame([
      bgR,
      VisibleTile(
        base: BigInt.one,
        id: fgR.id,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([50, 45, 70, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    pRatio.update(dropR);
      expect(await _screenPixel(pRatio, dropR, 60, 55, ratio: 2), 0xffc62828);

    final (pFrac, bgF, fgF) = await _primeLiftedPair();
    addTearDown(pFrac.dispose);
    final dragF = _frame([bgF], selection: _dragSelection(fgF, dx: 20.5, dy: 15.25));
    pFrac.update(dragF);
      expect(await _screenPixel(pFrac, dragF, 60, 55), 0xffc62828);
    final dropF = _frame([
      bgF,
      VisibleTile(
        base: BigInt.one,
        id: fgF.id,
        transform: const Transform(scale: 1, translateX: 20.5, translateY: 15.25),
        bounds: Float32List.fromList([50.5, 45.25, 70.5, 65.25]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    pFrac.update(dropF);
    expect(await _screenPixel(pFrac, dropF, 60, 55), 0xffc62828);

    final (pClip, bgC, fgC) = await _primeLiftedPair(fgX0: 0, fgY0: 30, fgX1: 20, fgY1: 50);
    addTearDown(pClip.dispose);
    final dragC = _frame([bgC], selection: _dragSelection(fgC, bounds: [0, 30, 20, 50]));
    pClip.update(dragC);
    await _screenPixel(pClip, dragC, 30, 55);
    final dropC = _frame([
      bgC,
      VisibleTile(
        base: BigInt.one,
        id: fgC.id,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([20, 45, 40, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    pClip.update(dropC);
      expect(await _screenPixel(pClip, dropC, 30, 55), 0xffc62828);
  });

  test('topOffset remains exact across pan, zoom, second drag, non-still paint, and dispose', () async {
    final (presenter, bgRef, fgRef) = await _primeLiftedPair();
    final drag = _frame([bgRef], selection: _dragSelection(fgRef, dx: 20, dy: 15));
    presenter.update(drag);
    await _screenPixel(presenter, drag, 60, 55);

    final drop = _frame([
      bgRef,
      VisibleTile(
        base: BigInt.one,
        id: fgRef.id,
        transform: const Transform(scale: 1, translateX: 20, translateY: 15),
        bounds: Float32List.fromList([50, 45, 70, 65]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(drop);
    expect(await _screenPixel(presenter, drop, 60, 55), 0xffc62828);

    final panned = _frame([
      VisibleTile(
        base: BigInt.one,
        id: bgRef.id,
        transform: const Transform(scale: 1, translateX: 5, translateY: 5),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(1),
      ),
      VisibleTile(
        base: BigInt.one,
        id: fgRef.id,
        transform: const Transform(scale: 1, translateX: 25, translateY: 20),
        bounds: Float32List.fromList([55, 50, 75, 70]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(panned);
    expect(await _screenPixel(presenter, panned, 20, 20), 0xff1565c0);
    expect(await _screenPixel(presenter, panned, 65, 60), 0xffc62828);
    expect(await _screenPixel(presenter, panned, 40, 40), 0xffffffff);

    final secondDrag = _frame(
      [
        VisibleTile(
          base: BigInt.one,
          id: bgRef.id,
          transform: const Transform(scale: 1, translateX: 5, translateY: 5),
          bounds: Float32List.fromList([10, 10, 30, 30]),
          contentGeneration: BigInt.from(1),
        ),
      ],
      selection: SelectionOut(
        bounds: Float32List.fromList([55, 50, 75, 70]),
        outline: Float32List(0),
        pivot: Float32List.fromList([65, 60]),
        moved: Float32List.fromList([10, 0]),
        scale: 1,
        angle: 0,
        hasInk: true,
        hasEmbed: false,
        lifted: [
          VisibleTile(
            base: BigInt.one,
            id: fgRef.id,
            transform: const Transform(scale: 1, translateX: 25, translateY: 20),
            bounds: Float32List.fromList([55, 50, 75, 70]),
            contentGeneration: BigInt.from(2),
          ),
        ],
      ),
    );
    presenter.update(secondDrag);
    expect(await _screenPixel(presenter, secondDrag, 75, 60), 0xffc62828);
    expect(await _screenPixel(presenter, secondDrag, 60, 60), 0xffffffff);

    presenter.dispose();
    expect(presenter.debugImageBytes, 0);
  });

  test('VelloTexture release composite handles fractional translation, immediate second drag, intervening edit, pressure, and floatIdle', () async {
    final core = _AdverseDirectCore();
    final transport = _AdverseDirectTransport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      floatingIdleDelay: const Duration(milliseconds: 20),
    )
      ..orderAllows = true
      ..viewport = _size;
    addTearDown(() async => texture.dispose());
    await texture.open();

    final bgTile = VisibleTile(
      base: BigInt.one,
      id: BigInt.from(1),
      transform: _id,
      changedMesh: _rectMesh(5, 5, 25, 25),
      changedStyles: _penRun(0xff202020),
      bounds: Float32List.fromList([5, 5, 25, 25]),
    );
    final fgTile = VisibleTile(
      base: BigInt.one,
      id: BigInt.from(2),
      transform: const Transform(scale: 1, translateX: -40, translateY: -40),
      changedMesh: _rectMesh(30, 30, 50, 50),
      changedStyles: _penRun(0xff202020),
      bounds: Float32List.fromList([30, 30, 50, 50]),
    );
    final bgRef = VisibleTile(base: BigInt.one, id: bgTile.id, transform: _id, bounds: bgTile.bounds);
    final fgRef = VisibleTile(base: BigInt.one, id: fgTile.id, transform: fgTile.transform, bounds: fgTile.bounds);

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
      [bgRef],
      1,
      view: 1,
      floating: VelloFloating(
        [fgRef],
        at: const ui.Offset(40, 40),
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
        bgRef,
        VisibleTile(
          base: BigInt.one,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 10.5, translateY: 5.25),
          bounds: Float32List.fromList([40.5, 35.25, 60.5, 55.25]),
        ),
      ],
      1,
      view: 1,
      rested: (50.5, 45.25, 1, 0, 0, 1),
    );
    expect(texture.covering, isTrue);
    expect(texture.coversFloating, isTrue);
    final clip = (texture.floatingLayer! as w.IgnorePointer).child! as w.ClipRect;
    final transform = clip.child! as w.Transform;
    final tex = transform.child! as w.Texture;
    expect(transform.transform.storage[12], 11);
    expect(transform.transform.storage[13], 5);
    expect(tex.filterQuality, ui.FilterQuality.none);

    texture.show(
      [bgRef],
      1,
      view: 1,
      floating: VelloFloating(
        [fgRef],
        at: const ui.Offset(55, 50),
        angle: 0,
        scale: 1,
        box: const ui.Rect.fromLTRB(-10, -10, 10, 10),
      ),
    );
    core.releaseHeld();
    await pumpEventQueue();
    expect(texture.lateFrames, greaterThanOrEqualTo(1));
    expect(texture.covering, isTrue);
    expect(texture.coversFloating, isTrue);

    core.holdNext = true;
    texture.show(
      [
        bgRef,
        VisibleTile(
          base: BigInt.one,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 15, translateY: 10),
          bounds: Float32List.fromList([45, 40, 65, 60]),
        ),
      ],
      1,
      view: 1,
      rested: (55, 50, 1, 0, 0, 1),
    );
    expect(texture.coversFloating, isTrue);
    texture.show(
      [
        bgRef,
        VisibleTile(
          base: BigInt.two,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 15, translateY: 10),
          changedMesh: _rectMesh(32, 32, 52, 52),
          changedStyles: _penRun(0xff202020),
          bounds: Float32List.fromList([47, 42, 67, 62]),
        ),
      ],
      1,
      view: 1,
    );
    expect(texture.coversFloating, isFalse);
    core.releaseHeld();
    await pumpEventQueue();

    texture.show(
      [
        bgRef,
        VisibleTile(
          base: BigInt.two,
          id: fgTile.id,
          transform: const Transform(scale: 1, translateX: 15, translateY: 10),
          bounds: Float32List.fromList([47, 42, 67, 62]),
        ),
      ],
      1,
      view: 1,
    );
    expect(texture.exactCovering, isTrue);
    expect(texture.coversFloating, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(transport.closedTargets.length, greaterThanOrEqualTo(1));

    texture.relieve();
    expect(texture.covering, isFalse);
    expect(texture.coversFloating, isFalse);
  });

  test('clonedFrom aliases picture, VelloTexture ink, and fallback safely across drop and dispose', () async {
    final fallback = VelloTiles(Frames(), preferGpu: false);
    final direct = DirectVelloTiles(Frames(), fallback: fallback);
    final texture = VelloTexture(
      frames: Frames(),
      core: _AdverseDirectCore(),
      transport: _AdverseDirectTransport(),
    )
      ..orderAllows = true
      ..viewport = _size;
    direct.texture = texture;
    await texture.open();

    final ackLog = <List<RetainedTileAck>>[];
    final presenter = TilePictures(vello: direct, onRetainedAcks: ackLog.add)..viewport = _size;
    addTearDown(presenter.dispose);

    final srcId = BigInt.from(10);
    final cloneId = BigInt.from(11);
    final srcTile = VisibleTile(
      base: BigInt.one,
      id: srcId,
      transform: _id,
      changedMesh: _rectMesh(10, 10, 30, 30),
      changedStyles: _penRun(0xff1565c0),
      bounds: Float32List.fromList([10, 10, 30, 30]),
      contentGeneration: BigInt.from(1),
    );
    presenter.update(_frame([srcTile]));
    expect(presenter.debugPicturesRecorded, 1);
    expect(presenter.debugClonedReused, 0);

    final fCloned = _frame([
      VisibleTile(base: BigInt.one, id: srcId, transform: _id, bounds: srcTile.bounds, contentGeneration: BigInt.from(1)),
      VisibleTile(
        base: BigInt.one,
        id: cloneId,
        transform: const Transform(scale: 1, translateX: 40, translateY: 30),
        bounds: Float32List.fromList([50, 40, 70, 60]),
        contentGeneration: BigInt.from(2),
        clonedFrom: srcId,
      ),
    ]);
    presenter.update(fCloned);
    expect(presenter.debugPicturesRecorded, 1);
    expect(presenter.debugClonedReused, 1);
    expect(ackLog.last.length, 2);

    texture.relieve();
    presenter.update(fCloned);
    expect(fallback.hasRetainedInk(cloneId), isTrue);
    expect(await _screenPixel(presenter, fCloned, 20, 20), 0xff1565c0);
    expect(await _screenPixel(presenter, fCloned, 60, 50), 0xff1565c0);

    final fCloneOnly = _frame([
      VisibleTile(
        base: BigInt.one,
        id: cloneId,
        transform: const Transform(scale: 1, translateX: 40, translateY: 30),
        bounds: Float32List.fromList([50, 40, 70, 60]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(fCloneOnly);
    expect(await _screenPixel(presenter, fCloneOnly, 60, 50), 0xff1565c0);
    expect(await _screenPixel(presenter, fCloneOnly, 20, 20), 0xffffffff);
  });
}

class _AdverseDirectCore implements DirectCore {
  int _nextId = 1;
  bool holdNext = false;
  final List<void Function()> _held = [];

  @override
  Future<VelloDirectTarget> open() async => VelloDirectTarget(
        id: _nextId++,
        slots: 2,
        adapter: 'Test GPU',
        deviceUuid: Uint8List(16),
        driverUuid: Uint8List(16),
        entry: 0,
        maxSide: 4096,
        budgetBytes: BigInt.from(64 << 20),
      );

  @override
  Future<VelloDirectFrame> render(int target, int generation, int width, int height,
      List<VelloInkTile> changed, List<BigInt> keep, List<VelloPlacement> placements) async {
    if (holdNext) {
      holdNext = false;
      final done = Completer<void>();
      _held.add(done.complete);
      await done.future;
    }
    return VelloDirectFrame(status: VelloDirectStatus.ready, slot: 0, generation: generation, width: width, height: height);
  }

  void releaseHeld() {
    for (final fn in _held.toList()) {
      fn();
    }
    _held.clear();
  }

  @override
  VelloDirectStatus discard(int target, int slot, int generation) => VelloDirectStatus.ready;

  @override
  Future<void> close(int target) async {}
}

class _AdverseDirectTransport implements InkTextureTransport {
  final List<int> closedTargets = [];

  @override
  set onFailed(void Function(int target, String reason)? callback) {}

  @override
  Future<List<int>> open(VelloDirectTarget target) async => [1, 2];

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {}

  @override
  Future<void> dropUnused(int target, int slot, int generation) async {}

  @override
  Future<void> close(int target) async {
    closedTargets.add(target);
  }

  @override
  Future<Map<String, Object?>> stats(int target) async => const {};
}
