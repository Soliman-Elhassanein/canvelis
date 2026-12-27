import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' as core;
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _NeverReadyRasterizer implements VelloRasterizer {
  @override
  Future<VelloResult?> raster(VelloRequest request) => Completer<VelloResult?>().future;
}

class _AlwaysReadyCompositor implements VelloCompositor {
  int calls = 0;

  @override
  Future<bool> put(int id, ui.Image image) async => true;

  @override
  void drop(int id) {}

  @override
  Future<void> trim() async {}

  @override
  Future<Composed?> compose(VelloScene scene) async {
    calls++;
    final rec = ui.PictureRecorder();
    ui.Canvas(rec).drawRect(
      ui.Rect.fromLTWH(0, 0, scene.width.toDouble(), scene.height.toDouble()),
      ui.Paint()..color = const ui.Color(0xffffffff),
    );
    final pic = rec.endRecording();
    final image = await pic.toImage(scene.width, scene.height);
    pic.dispose();
    return (image: image, gpu: true);
  }
}

class _CountingDirectCore implements DirectCore {
  int renders = 0;
  final List<int> renderedGenerations = [];

  @override
  Future<VelloDirectTarget> open() async => VelloDirectTarget(
        id: 7,
        slots: 3,
        adapter: 'Test Hardware GPU',
        deviceUuid: Uint8List(16),
        driverUuid: Uint8List(16),
        entry: 0,
        maxSide: 8192,
        budgetBytes: BigInt.from(256 << 20),
      );

  @override
  Future<VelloDirectFrame> render(int target, int generation, List<VelloInkTile> changed, List<BigInt> keep,
      VelloPicture picture) async {
    renders++;
    renderedGenerations.add(generation);
    return VelloDirectFrame(
      status: VelloDirectStatus.ready,
      slot: renders % 3,
      generation: generation,
      width: picture.width,
      height: picture.height,
    );
  }

  @override
  VelloDirectStatus discard(int target, int slot, int generation) => VelloDirectStatus.ready;

  @override
  Future<void> close(int target) async {}
}

class _NoopTransport implements InkTextureTransport {
  @override
  set onFailed(void Function(int target, String reason)? callback) {}

  @override
  Future<List<int>> open(VelloDirectTarget target) async => [101, 102, 103];

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {}

  @override
  Future<void> dropUnused(int target, int slot, int generation) async {}

  @override
  Future<void> close(int target) async {}

  @override
  Future<Map<String, Object?>> stats(int target) async => const {};
}

core.VisibleTile _densePenTile(
  int id, {
  int contours = 300,
  double scale = 1.0,
  double tx = 100.0,
  double ty = 100.0,
  double span = 200.0,
  int color = 0xff111111,
  bool includeMesh = true,
  int base = 1,
}) {
  final pts = <double>[];
  final counts = <int>[];
  for (var i = 0; i < contours; i++) {
    final x = (i % 20) * (span / 20.0);
    final y = (i ~/ 20) * (span / 20.0);
    pts.addAll([x, y, x + 4, y, x + 4, y + 4, x, y + 4]);
    counts.add(4);
  }
  return core.VisibleTile(
    base: BigInt.from(base),
    id: BigInt.from(id),
    transform: core.Transform(scale: scale, translateX: tx, translateY: ty),
    bounds: Float32List.fromList([0, 0, span, span]),
    changedMesh: includeMesh
        ? Mesh(
            vertices: Float32List(0),
            indices: Uint32List(0),
            outlinePoints: Float32List.fromList(pts),
            outlineCounts: Uint32List.fromList(counts),
          )
        : null,
    changedStyles: includeMesh
        ? [
            core.StyleRun(
              color: color,
              isHighlighter: false,
              indexStart: 0,
              indexCount: 0,
              outlineStart: 0,
              outlineCount: contours,
              outlinePointStart: 0,
              bounds: Float32List.fromList([0, 0, span, span]),
            ),
          ]
        : null,
  );
}

FrameOut _infiniteFrame(List<core.VisibleTile> tiles, {InkMark? mark}) => FrameOut(
      mark: mark ?? markOf(tiles),
      spaceKind: SpaceKind.infinite,
      infinitePaper: const PaperSpecOut(
        pattern: PaperPattern.blank,
        paperColor: 0xffffffff,
        basePattern: PaperPattern.grid,
        spacingMm: 8,
        marginEnabled: false,
        marginMm: 20,
        lineColor: 0xffe0e0e0,
        imageCoverFit: true,
      ),
      infinitePattern: null,
      pages: const [],
      pageCount: 0,
      activePageIndex: 0,
      tiles: tiles,
      activeMesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0),
      ),
      activeStyle: null,
      activeTransform: null,
      activeTip: null,
      activeLast: null,
      selection: null,
      pinnedEmbeds: const [],
      floatingEmbeds: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  test(
    'composed backdrop preserves CPU Vello pixels when a Vello tile is not ready',
    () async {
    final compRaster = _AlwaysReadyCompositor();
    final composer = VelloComposer(Frames(), compositor: compRaster);
    final vello = VelloTiles(Frames(), preferGpu: false, rasterizer: _NeverReadyRasterizer());
    final pictures = FlutterPresenter(vello: vello, composer: composer)
      ..viewport = const ui.Size(600, 500)
      ..pixelRatio = 1.0;

    final t0 = _densePenTile(1, scale: 1.0, tx: 100, ty: 100, span: 120);
    final f0 = _infiniteFrame([t0]);
    pictures.update(f0);

    void paintFrame(FrameOut f) {
      final rec = ui.PictureRecorder();
      pictures.paint(ui.Canvas(rec), f, pixelRatio: 1.0);
      rec.endRecording().dispose();
    }

    paintFrame(f0);
    await pictures.screenUpload.whenIdle;
    paintFrame(f0);
    expect(compRaster.calls, greaterThan(0));

    final t1 = _densePenTile(1, scale: 1.25, tx: 75, ty: 75, span: 120, includeMesh: false);
    final f1 = _infiniteFrame([t1]);
    pictures.update(f1);
    paintFrame(f1);

    expect(pictures.lastInkPath, InkPresentationPath.cpuReadback);
    expect(pictures.lastCompositionPath, CompositionPresentationPath.velloComposed);

    pictures.dispose();
    vello.dispose();
    composer.dispose();
  });

  test('honest path attribution: unknown before paint, transitions between cached fallback and direct', () async {
    final coreDirect = _CountingDirectCore();
    final transport = _NoopTransport();
    final texture = VelloTexture(
      frames: Frames(),
      core: coreDirect,
      transport: transport,
    )
      ..viewport = const ui.Size(600, 500)
      ..orderAllows = true;
    await texture.open();
    final direct = DirectVelloTiles(Frames())..texture = texture;
    final pictures = FlutterPresenter(vello: direct)
      ..viewport = const ui.Size(600, 500)
      ..pixelRatio = 1.0;

    final t0 = _densePenTile(1, contours: 300, scale: 1.0, tx: 100, ty: 100, span: 120);
    final f0 = _infiniteFrame([t0]);
    pictures.update(f0);
    expect(pictures.lastInkPath, InkPresentationPath.unknown,
        reason: 'before paint runs, ink path must be unknown, not vectorFallback');

    void paintFrame(FrameOut f) {
      final rec = ui.PictureRecorder();
      pictures.paint(ui.Canvas(rec), f, pixelRatio: 1.0);
      rec.endRecording().dispose();
    }

    paintFrame(f0);
    paintFrame(f0);
    expect(pictures.lastInkPath, InkPresentationPath.cpuReadback);

    await Future<void>.delayed(const Duration(milliseconds: 20));
    final f0Settled = _infiniteFrame([
      _densePenTile(1, contours: 300, scale: 1.0, tx: 100, ty: 100, span: 120, includeMesh: false),
    ]);
    pictures.update(f0Settled);
    paintFrame(f0Settled);
    expect(pictures.lastInkPath, InkPresentationPath.gpuDirect,
        reason: 'once direct texture covers, ink path transitions to gpuDirect');

    final fDeep = _infiniteFrame([
      _densePenTile(1, contours: 300, scale: 2.5, tx: 20, ty: 20, span: 120, includeMesh: false),
    ], mark: mark(2.5, 20, 20, canvas: 2));
    pictures.update(fDeep);
    paintFrame(fDeep);
    expect(pictures.lastInkPath, isNot(InkPresentationPath.gpuDirect));

    pictures.dispose();
  });

  test('VelloTexture handles fractional DPI pan, settle refinement, and selection/page order guards', () async {
    final coreDirect = _CountingDirectCore();
    final transport = _NoopTransport();
    final texture = VelloTexture(
      frames: Frames(),
      core: coreDirect,
      transport: transport,
      motionSettleDelay: const Duration(milliseconds: 40),
    )
      ..viewport = const ui.Size(800, 600)
      ..orderAllows = true;
    await texture.open();

    final t0 = _densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 150, span: 100);
    texture.show([t0], 1.25);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 150, span: 100, includeMesh: false)], 1.25);
    expect(texture.exactCovering, isTrue);

    final rendersBefore = coreDirect.renders;
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 201, ty: 150, span: 100, includeMesh: false)], 1.25);
    expect(texture.covering, isTrue);
    expect(texture.exactCovering, isFalse);
    expect(coreDirect.renders, rendersBefore, reason: 'motion debounce avoids redundant immediate re-render');

    await Future<void>.delayed(const Duration(milliseconds: 80));
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 201, ty: 150, span: 100, includeMesh: false)], 1.25);
    expect(coreDirect.renders, greaterThan(rendersBefore));
    expect(texture.exactCovering, isTrue);

    texture.orderAllows = false;
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 201, ty: 150, span: 100, includeMesh: false)], 1.25);
    expect(texture.covering, isFalse);

    await texture.dispose();
  });

  test('composed backdrop + cached fallback matches pure vector pixels at 375, 800, and 1200 widths', () async {
    for (final width in [375.0, 800.0, 1200.0]) {
      const height = 400.0;
      final size = ui.Size(width, height);
      final comp = _AlwaysReadyCompositor();
      final composer = VelloComposer(Frames(), compositor: comp);
      final vello = VelloTiles(Frames(), preferGpu: false, rasterizer: _NeverReadyRasterizer());
      final withCompose = FlutterPresenter(vello: vello, composer: composer)
        ..viewport = size
        ..pixelRatio = 1.0;
      final reference = FlutterPresenter()
        ..viewport = size
        ..pixelRatio = 1.0;

      final t0 = _densePenTile(1, contours: 300, scale: 1.0, tx: 60, ty: 60, span: 120);
      final f0 = _infiniteFrame([t0]);
      withCompose.update(f0);
      reference.update(f0);

      Future<ByteData> renderBytes(FlutterPresenter p, FrameOut f, {double? ratio}) async {
        final rec = ui.PictureRecorder();
        p.paint(ui.Canvas(rec), f, pixelRatio: ratio);
        final pic = rec.endRecording();
        final img = await pic.toImage(width.toInt(), height.toInt());
        final bytes = (await img.toByteData())!;
        img.dispose();
        pic.dispose();
        return bytes;
      }

      await renderBytes(withCompose, f0, ratio: 1.0);
      await withCompose.screenUpload.whenIdle;
      await renderBytes(withCompose, f0, ratio: 1.0);

      final tPan = _densePenTile(1, contours: 300, scale: 1.0, tx: 72, ty: 68, span: 120, includeMesh: false);
      final fPan = _infiniteFrame([tPan]);
      withCompose.update(fPan);
      reference.update(fPan);

      final actual = await renderBytes(withCompose, fPan, ratio: 1.0);
      final expected = await renderBytes(reference, fPan, ratio: null);

      var inkPixels = 0;
      var diffPixels = 0;
      for (var i = 0; i < expected.lengthInBytes; i += 4) {
        final a = actual.getUint32(i);
        final e = expected.getUint32(i);
        if (e != 0xffffffff) inkPixels++;
        if (a != e) diffPixels++;
      }
      expect(inkPixels, greaterThan(500), reason: 'ink visible at ${width.toInt()}px');
      expect(diffPixels, 0, reason: 'composed cached pan must match vector pixels at ${width.toInt()}px');
      expect(withCompose.lastInkPath, InkPresentationPath.cpuReadback);
      expect(withCompose.lastCompositionPath, CompositionPresentationPath.velloComposed);

      withCompose.dispose();
      reference.dispose();
      vello.dispose();
      composer.dispose();
    }
  });

  test('VelloTexture reuses current-content GPU texture during safe pan/zoom and refines on settle', () async {
    final core = _CountingDirectCore();
    final transport = _NoopTransport();
    var changes = 0;
    final texture = VelloTexture(
      frames: Frames(() => changes++),
      core: core,
      transport: transport,
    )
      ..viewport = const ui.Size(800, 700)
      ..orderAllows = true;
    await texture.open();

    final t0 = _densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 200, span: 100);
    texture.show([t0], 2.0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(core.renders, 1);

    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 200, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue);

    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 212, ty: 206, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue, reason: 'safe pan should reuse current-content GPU texture');
    expect(texture.layer, isNotNull);

    texture.show([_densePenTile(1, contours: 8, scale: 1.2, tx: 180, ty: 180, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue, reason: 'safe zoom should reuse current-content GPU texture');

    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 200, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue);

    texture.show([_densePenTile(1, contours: 8, scale: 2.5, tx: 50, ty: 50, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue, reason: 'a deep zoom stretches the old texture until the next is up');

    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 205, ty: 205, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue);
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 205, ty: 205, span: 100, color: 0xffd93025, base: 2)], 2.0);
    expect((texture.covering, texture.exactCovering), (true, false), reason: 'an edit in the middle of a move keeps the old texture until the next is up');

    await Future<void>.delayed(const Duration(milliseconds: 120));
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 205, ty: 205, span: 100, includeMesh: false, base: 2)], 2.0);
    expect(texture.covering, isTrue);
    texture.show([
      _densePenTile(1, contours: 8, scale: 1.0, tx: 210, ty: 205, span: 100, includeMesh: false, base: 2),
      _densePenTile(2, contours: 4, scale: 1.0, tx: 400, ty: 205, span: 50, includeMesh: true),
    ], 2.0);
    expect((texture.covering, texture.exactCovering), (true, false), reason: 'a new tile without its added ink comes one image later');

    final edgeTile = _densePenTile(3, contours: 8, scale: 1.0, tx: -30, ty: 200, span: 100, includeMesh: true);
    texture.show([edgeTile], 2.0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    texture.show([_densePenTile(3, contours: 8, scale: 1.0, tx: -30, ty: 200, span: 100, includeMesh: false)], 2.0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    texture.show([_densePenTile(3, contours: 8, scale: 1.0, tx: -30, ty: 200, span: 100, includeMesh: false)], 2.0);
    expect(texture.covering, isTrue);
    texture.show([_densePenTile(3, contours: 8, scale: 1.0, tx: 10, ty: 200, span: 100, includeMesh: false)], 2.0);
    expect(texture.kept, const ui.Rect.fromLTRB(40.5, 0, 800, 700), reason: 'a pan that reveals clipped ink keeps only what was drawn');

    expect(changes, greaterThan(0));
    await texture.dispose();
  });

  test('repeated identical post-pan updates faster than motionSettleDelay still refine to exact', () async {
    final coreDirect = _CountingDirectCore();
    final transport = _NoopTransport();
    final texture = VelloTexture(
      frames: Frames(),
      core: coreDirect,
      transport: transport,
      motionSettleDelay: const Duration(milliseconds: 50),
    )
      ..viewport = const ui.Size(800, 700)
      ..orderAllows = true;
    await texture.open();

    final t0 = _densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 200, span: 100);
    texture.show([t0], 2.0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    texture.show([_densePenTile(1, contours: 8, scale: 1.0, tx: 200, ty: 200, span: 100, includeMesh: false)], 2.0);
    expect(texture.exactCovering, isTrue);

    final panned = [_densePenTile(1, contours: 8, scale: 1.0, tx: 215, ty: 208, span: 100, includeMesh: false)];
    final rendersBefore = coreDirect.renders;
    texture.show(panned, 2.0);
    expect(texture.covering, isTrue);
    expect(texture.exactCovering, isFalse);

    for (var i = 0; i < 12; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      texture.show(panned, 2.0);
    }

    expect(coreDirect.renders, greaterThan(rendersBefore),
        reason: 'repeated unchanged updates must not starve exact settle refinement');
    expect(texture.exactCovering, isTrue,
        reason: 'texture must reach exactCovering after motion stops despite unrelated repaints');
    await texture.dispose();
  });

  test('omitted tile moved to floating or edited refuses motion reuse', () async {
    final coreDirect = _CountingDirectCore();
    final transport = _NoopTransport();
    final texture = VelloTexture(
      frames: Frames(),
      core: coreDirect,
      transport: transport,
    )
      ..viewport = const ui.Size(800, 700)
      ..orderAllows = true;
    await texture.open();

    final t1 = _densePenTile(1, contours: 4, scale: 1.0, tx: 100, ty: 100, span: 80);
    final t2 = _densePenTile(2, contours: 4, scale: 1.0, tx: 300, ty: 100, span: 80);
    texture.show([t1, t2], 1.0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    texture.show([
      _densePenTile(1, contours: 4, scale: 1.0, tx: 100, ty: 100, span: 80, includeMesh: false),
      _densePenTile(2, contours: 4, scale: 1.0, tx: 300, ty: 100, span: 80, includeMesh: false),
    ], 1.0);
    expect(texture.exactCovering, isTrue);

    texture.show(
      [_densePenTile(1, contours: 4, scale: 1.0, tx: 110, ty: 100, span: 80, includeMesh: false)],
      1.0,
      floating: VelloFloating(
        [_densePenTile(2, contours: 4, scale: 1.0, tx: 0, ty: 0, span: 80, includeMesh: false)],
        at: const ui.Offset(300, 100),
        angle: 0,
        scale: 1,
        box: const ui.Rect.fromLTWH(0, 0, 80, 80),
      ),
    );
    expect(texture.covering, isFalse,
        reason: 'omitted tile moved to floating must not reuse committed texture containing it');
    await texture.dispose();
  });

  group('ink past the edge of the screen', () {
    late VelloTexture texture;
    core.VisibleTile tile(int id, double x, {double y = 200, double scale = 1, bool includeMesh = false}) =>
        _densePenTile(id, contours: 40, scale: scale, tx: x, ty: y, span: 100, includeMesh: includeMesh);

    Future<void> settled(List<core.VisibleTile> Function({bool includeMesh}) tiles) async {
      texture = VelloTexture(frames: Frames(), core: _CountingDirectCore(), transport: _NoopTransport())
        ..viewport = const ui.Size(800, 600)
        ..orderAllows = true;
      addTearDown(() => texture.dispose());
      await texture.open();
      texture.show(tiles(includeMesh: true), 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      texture.show(tiles(includeMesh: false), 1);
      expect(texture.exactCovering, isTrue);
    }

    test('a pan keeps its image after a tile leaves the view', () async {
      await settled(({includeMesh = false}) =>
          [tile(1, 5, includeMesh: includeMesh), tile(2, 400, includeMesh: includeMesh)]);
      for (final moved in [120.0, 130.0, 140.0]) {
        texture.show([tile(2, 400 - moved)], 1);
        expect(texture.covering, isTrue, reason: 'panned by $moved');
      }
    });

    test('zooming in keeps an image whose cut off ink stays off screen', () async {
      await settled(({includeMesh = false}) =>
          [tile(1, -30, includeMesh: includeMesh), tile(2, 400, includeMesh: includeMesh)]);
      for (final s in [1.01, 1.2, 1.5]) {
        texture.show([
          tile(1, 400 + (-30 - 400) * s, y: 300 + (200 - 300) * s, scale: s),
          tile(2, 400, y: 300 + (200 - 300) * s, scale: s),
        ], 1);
        expect(texture.covering, isTrue, reason: 'zoomed in by $s');
      }
    });

    test('zooming out keeps only the part of the image it had drawn', () async {
      await settled(({includeMesh = false}) => [tile(1, -30, includeMesh: includeMesh)]);
      texture.show([tile(1, 400 + (-30 - 400) * 0.95, y: 300 + (200 - 300) * 0.95, scale: 0.95)], 1);
      expect(texture.kept, const ui.Rect.fromLTRB(21, 16, 779, 584));
    });

    test('a pan along the edge keeps an image cut off at that edge', () async {
      await settled(({includeMesh = false}) => [tile(1, -30, includeMesh: includeMesh)]);
      texture.show([tile(1, -30, y: 220)], 1);
      expect(texture.covering, isTrue);
      expect(texture.kept, isNull);
      texture.show([tile(1, -20, y: 220)], 1);
      expect(texture.kept, const ui.Rect.fromLTRB(11, 21, 800, 600));
    });

    test('a tile that comes back unchanged keeps the image that still shows it', () async {
      core.VisibleTile known(int id, double x, {bool includeMesh = false}) {
        final it = tile(id, x, includeMesh: includeMesh);
        return core.VisibleTile(base: BigInt.one, id: it.id, transform: it.transform, bounds: it.bounds, changedMesh: it.changedMesh,
            changedStyles: it.changedStyles, contentGeneration: BigInt.from(id));
      }

      await settled(({includeMesh = false}) =>
          [known(1, 5, includeMesh: includeMesh), known(2, 400, includeMesh: includeMesh)]);
      texture.show([known(2, 280)], 1);
      texture.show([known(1, 6, includeMesh: true), known(2, 401)], 1);
      expect(texture.covering, isTrue);
    });

    test('new ink inside the kept part keeps the image until the next one', () async {
      await settled(({includeMesh = false}) => [tile(1, 300, includeMesh: includeMesh)]);
      texture.show([tile(1, 310), tile(2, 500, includeMesh: true)], 1);
      expect((texture.covering, texture.exactCovering), (true, false));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      texture.show([tile(1, 310), tile(2, 500)], 1);
      expect(texture.exactCovering, isTrue);
    });
  });
}
