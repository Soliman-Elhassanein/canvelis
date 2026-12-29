import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _Rasterizer implements VelloRasterizer {
  VelloRequest? last;

  @override
  Future<VelloResult?> raster(VelloRequest request) async {
    last = request;
    return null;
  }
}

VisibleTile _live(Mesh mesh, {Transform transform = unmoved}) => VisibleTile(
  id: VelloTiles.liveId,
  bounds: Float32List(4),
  transform: transform,
  changedMesh: mesh,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('changing visible ink skips raster bounds until the stroke settles', () {
    final rasterizer = _Rasterizer();
    final tiles = VelloTiles(Frames(), rasterizer: rasterizer)..viewport = const ui.Size(100, 100);
    addTearDown(tiles.dispose);
    for (final end in [80.0, 90.0, 60.0]) {
      final mesh = rectMesh(10, 10, end, 20);
      final tile = _live(mesh);
      tiles.update([tile], 1);
      expect(tiles.inkOf(tile.id)!.points, same(mesh.outlinePoints));
      expect(tiles.canPaint(tile, 1), isFalse);
      expect(tiles.ready, 0);
      expect(tiles.debugLiveBounds, isNull);
    }
    tiles.update([_live(rectMesh(10, 10, 60, 20))], 1);
    expect(tiles.debugLiveBounds, const ui.Rect.fromLTRB(10, 10, 60, 20));
    expect(rasterizer.last!.points, [0, 0, 50, 0, 50, 10, 0, 10]);
    tiles.update([], 1);
    expect(tiles.inkOf(VelloTiles.liveId), isNull);
  });

  test('live coverage still skips offscreen and zero-area bounds', () {
    final tiles = VelloTiles(Frames())..viewport = const ui.Size(100, 100);
    addTearDown(tiles.dispose);
    const shifted = Transform(scale: 2, translateX: -80, translateY: 0);
    for (final tile in [
      _live(rectMesh(10, 10, 40, 20), transform: shifted),
      _live(rectMesh(10, 10, 90, 10)),
    ]) {
      tiles.update([tile], 1);
      expect(tiles.canPaint(tile, 1), isTrue);
    }
    final mesh = rectMesh(10, 10, 41, 20);
    mesh.outlinePoints[4] = 39;
    final crossing = _live(mesh, transform: shifted);
    tiles.update([crossing], 1);
    expect(tiles.canPaint(crossing, 1), isFalse);
    expect(tiles.debugLiveBounds, const ui.Rect.fromLTRB(10, 10, 41, 20));
  });
}
