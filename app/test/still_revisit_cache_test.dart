import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

const _viewport = ui.Size(120, 120);
final _zeroBounds = Float32List(4);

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

Mesh _boxMesh(double x0, double y0, double x1, double y1) => Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([x0, y0, x1, y0, x1, y1, x0, y1]),
      outlineCounts: Uint32List.fromList([4]),
    );

VisibleTile _styledTile(
  int id, {
  required Mesh? mesh,
  required int color,
  bool isHighlighter = false,
  double scale = 1.0,
  double tx = 0.0,
  double ty = 0.0,
  int? gen,
}) =>
    VisibleTile(
      id: BigInt.from(id),
      transform: Transform(scale: scale, translateX: tx, translateY: ty),
      bounds: _zeroBounds,
      changedMesh: mesh,
      changedStyles: mesh == null
          ? null
          : [
              StyleRun(
                color: color,
                isHighlighter: isHighlighter,
                indexStart: 0,
                indexCount: 0,
                outlineStart: 0,
                outlineCount: 1,
                outlinePointStart: 0,
                bounds: Float32List.fromList([0, 0, 120, 120]),
              ),
            ],
      contentGeneration: gen == null ? null : BigInt.from(gen),
    );

FrameOut _frame(List<VisibleTile> tiles, {PaperSpecOut? paper}) => FrameOut(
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
      selection: null,
      infinitePaper: paper ?? _lightPaper,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

Future<Uint8List> _renderRgba(TilePictures presenter, FrameOut frame, {double ratio = 1.0}) async {
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio, selectionChrome: false);
  final pic = recorder.endRecording();
  final img = await pic.toImage((_viewport.width * ratio).ceil(), (_viewport.height * ratio).ceil());
  final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final copy = Uint8List.fromList(data.buffer.asUint8List());
  img.dispose();
  pic.dispose();
  return copy;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('revisiting settled mixed highlighter view reuses bounded still cache with exact pixels', () async {
    final presenter = TilePictures()..viewport = _viewport;
    addTearDown(presenter.dispose);

    final viewATiles = [
      _styledTile(1, mesh: _boxMesh(10, 10, 60, 60), color: 0xffffeb3b, isHighlighter: true, gen: 11),
      _styledTile(2, mesh: _boxMesh(30, 30, 80, 80), color: 0xff1565c0, isHighlighter: false, gen: 12),
    ];
    final viewBTiles = [
      _styledTile(3, mesh: _boxMesh(70, 70, 110, 110), color: 0xffc62828, isHighlighter: false, gen: 21),
    ];

    final frameA = _frame(viewATiles);
    presenter.update(frameA);
    await _renderRgba(presenter, frameA);
    await _renderRgba(presenter, frameA);
    expect(presenter.lastInkPath, InkPresentationPath.cachedFallback);

    final frameB = _frame(viewBTiles);
    presenter.update(frameB);
    await _renderRgba(presenter, frameB);
    await _renderRgba(presenter, frameB);

    final imagesBefore = presenter.debugImagesMade;
    final hitsBefore = presenter.debugStillCacheHits;
    final revisitA = _frame([
      _styledTile(1, mesh: _boxMesh(10, 10, 60, 60), color: 0xffffeb3b, isHighlighter: true, gen: 11),
      _styledTile(2, mesh: _boxMesh(30, 30, 80, 80), color: 0xff1565c0, isHighlighter: false, gen: 12),
    ]);
    presenter.update(revisitA);
    final cachedPixels = await _renderRgba(presenter, revisitA);

    expect(presenter.debugStillCacheHits, hitsBefore + 1);
    expect(presenter.debugImagesMade, imagesBefore);
    expect(presenter.lastInkPath, InkPresentationPath.cachedFallback);

    final fresh = TilePictures()..viewport = _viewport;
    addTearDown(fresh.dispose);
    fresh.update(revisitA);
    final refPixels = await _renderRgba(fresh, revisitA);
    expect(cachedPixels, refPixels);
  });

  test('still revisit cache invalidates on content generation, fractional zoom, overlap, dark paper, and relieve', () async {
    final presenter = TilePictures()..viewport = _viewport;
    addTearDown(presenter.dispose);

    List<VisibleTile> viewA({int gen2 = 12, double tx = 0.0, Mesh? mesh2}) => [
          _styledTile(1, mesh: _boxMesh(10, 10, 60, 60), color: 0xffffeb3b, isHighlighter: true, gen: 11),
          _styledTile(2, mesh: mesh2 ?? _boxMesh(30, 30, 80, 80), color: 0x801565c0, isHighlighter: false, tx: tx, gen: gen2),
        ];
    final viewB = _frame([
      _styledTile(3, mesh: _boxMesh(70, 70, 110, 110), color: 0xffc62828, isHighlighter: false, gen: 21),
    ]);

    final a0 = _frame(viewA());
    presenter.update(a0);
    await _renderRgba(presenter, a0);
    await _renderRgba(presenter, a0);
    presenter.update(viewB);
    await _renderRgba(presenter, viewB);

    final hits0 = presenter.debugStillCacheHits;
    final editedA = _frame(viewA(gen2: 13, mesh2: _boxMesh(50, 50, 100, 100)));
    presenter.update(editedA);
    final editedPixels = await _renderRgba(presenter, editedA);
    expect(presenter.debugStillCacheHits, hits0);

    final refEdited = TilePictures()..viewport = _viewport;
    addTearDown(refEdited.dispose);
    refEdited.update(editedA);
    expect(editedPixels, await _renderRgba(refEdited, editedA));

    presenter.update(viewB);
    await _renderRgba(presenter, viewB);
    final fracA = _frame(viewA(tx: 0.25));
    presenter.update(fracA);
    await _renderRgba(presenter, fracA);
    expect(presenter.debugStillCacheHits, hits0);

    presenter.overlap = HighlighterOverlap.darken;
    presenter.update(a0);
    final darkenPixels = await _renderRgba(presenter, a0);
    expect(presenter.debugStillCacheHits, hits0);
    final refDarken = TilePictures()
      ..viewport = _viewport
      ..overlap = HighlighterOverlap.darken;
    addTearDown(refDarken.dispose);
    refDarken.update(a0);
    expect(darkenPixels, await _renderRgba(refDarken, a0));

    final darkFrame = _frame(viewA(), paper: _darkPaper);
    presenter.update(darkFrame);
    final darkPixels = await _renderRgba(presenter, darkFrame);
    expect(presenter.debugStillCacheHits, hits0);
    final refDark = TilePictures()
      ..viewport = _viewport
      ..overlap = HighlighterOverlap.darken;
    addTearDown(refDark.dispose);
    refDark.update(darkFrame);
    expect(darkPixels, await _renderRgba(refDark, darkFrame));

    presenter.overlap = HighlighterOverlap.blend;
    presenter.update(a0);
    await _renderRgba(presenter, a0);
    await _renderRgba(presenter, a0);
    presenter.update(viewB);
    await _renderRgba(presenter, viewB);
    presenter.relieve();
    final hitsBeforeRelieved = presenter.debugStillCacheHits;
    presenter.update(a0);
    await _renderRgba(presenter, a0);
    expect(presenter.debugStillCacheHits, hitsBeforeRelieved);
  });

  test('still revisit cache bounds retained images under repeated distinct views', () async {
    final presenter = TilePictures()..viewport = _viewport;
    addTearDown(presenter.dispose);

    for (var i = 0; i < 10; i++) {
      final f = _frame([
        _styledTile(100 + i, mesh: _boxMesh(10 + i.toDouble(), 10, 60, 60), color: 0xffffeb3b, isHighlighter: true, gen: 100 + i),
      ]);
      presenter.update(f);
      await _renderRgba(presenter, f);
      await _renderRgba(presenter, f);
    }

    final singleImageBytes = 120 * 120 * 4;
    expect(presenter.debugImageBytes, lessThanOrEqualTo(singleImageBytes * 5));
    presenter.relieve();
    expect(presenter.debugImageBytes, lessThanOrEqualTo(singleImageBytes));
  });
}
