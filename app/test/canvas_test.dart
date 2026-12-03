import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';

Mesh triangles(List<double> positions) => Mesh(
  vertices: Float32List.fromList(positions),
  indices: Uint32List.fromList(List.generate(positions.length ~/ 2, (i) => i)),
);

FrameOut tileFrame(Mesh? mesh, {double scale = 1, double x = 0}) => FrameOut(
  tiles: [VisibleTile(id: BigInt.one,
    transform: Transform(scale: scale, translateX: x, translateY: 0),
    changedMesh: mesh, bounds: Float32List(4))],
  activeMesh: triangles([]),
);

Future<ByteData> pixels(void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(64, 64);
  final data = (await image.toByteData())!;
  image.dispose();
  picture.dispose();
  return data;
}

int alpha(ByteData data, int x, int y) => data.getUint8((y * 64 + x) * 4 + 3);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('changed visible stroke set replaces tile, unchanged tile replays transformed', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final both = tileFrame(triangles([
      0, 0, 40, 0, 0, 40,
      50, 50, 60, 50, 50, 60,
    ]));
    pictures.update(both);
    var data = await pixels((canvas) => pictures.paint(canvas, both));
    expect(alpha(data, 2, 2), 255);
    expect(alpha(data, 51, 51), 255);

    final onlyLarge = tileFrame(triangles([0, 0, 40, 0, 0, 40]), scale: 0.5);
    pictures.update(onlyLarge);
    data = await pixels((canvas) => pictures.paint(canvas, onlyLarge));
    expect(alpha(data, 2, 2), 255);
    expect(alpha(data, 26, 26), 0);

    final unchanged = tileFrame(null, scale: 0.5, x: 20);
    pictures.update(unchanged);
    data = await pixels((canvas) => pictures.paint(canvas, unchanged));
    expect(alpha(data, 2, 2), 0);
    expect(alpha(data, 22, 2), 255);

    final empty = FrameOut(tiles: [], activeMesh: triangles([]));
    pictures.update(empty);
    data = await pixels((canvas) => pictures.paint(canvas, empty));
    expect(alpha(data, 22, 2), 0);
    pictures.update(both);
    data = await pixels((canvas) => pictures.paint(canvas, both));
    expect(alpha(data, 51, 51), 255);
  });

  test('more than 65535 referenced vertices draws the final triangle without wrapping', () async {
    final positions = <double>[];
    for (var i = 0; i < 21845; i++) {
      positions.addAll([0, 0, 10, 0, 0, 10]);
    }
    positions.addAll([30, 30, 40, 30, 30, 40]);
    final mesh = triangles(positions);
    final data = await pixels((canvas) => drawMesh(canvas, mesh));
    expect(alpha(data, 2, 2), 255);
    expect(alpha(data, 32, 32), 255);
    expect(alpha(data, 20, 20), 0);
  });

  test('active mesh uses its own transform on every frame', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final frame = FrameOut(tiles: [], activeMesh: triangles([0, 0, 10, 0, 0, 10]),
      activeTransform: const Transform(scale: 2, translateX: 20, translateY: 10));
    final data = await pixels((canvas) => pictures.paint(canvas, frame));
    expect(alpha(data, 22, 12), 255);
    expect(alpha(data, 2, 2), 0);
  });
}
