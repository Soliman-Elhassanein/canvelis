import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas.dart';
import 'package:canvelis/settings.dart';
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
  spaceKind: SpaceKind.infinite,
  pages: const [],
  activePageIndex: 0,
  pageCount: 0,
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

int rgb(ByteData data, int x, int y) {
  final i = (y * 64 + x) * 4;
  return data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
}

StyleRun run(int color, int start, int count, {bool highlighter = false}) => StyleRun(
  color: color, isHighlighter: highlighter, indexStart: start, indexCount: count,
  bounds: Float32List.fromList([0, 0, 64, 64]));

/// White paper with a dark ink bar across rows 20 to 27.
void paper(ui.Canvas canvas) {
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
  canvas.drawRect(const ui.Rect.fromLTWH(0, 20, 64, 8), ui.Paint()..color = const ui.Color(0xff202020));
}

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

    final empty = FrameOut(
      tiles: [],
      activeMesh: triangles([]),
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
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
    final frame = FrameOut(
      tiles: [],
      activeMesh: triangles([0, 0, 10, 0, 0, 10]),
      activeTransform: const Transform(scale: 2, translateX: 20, translateY: 10),
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    final data = await pixels((canvas) => pictures.paint(canvas, frame));
    expect(alpha(data, 22, 12), 255);
    expect(alpha(data, 2, 2), 0);
  });

  test('style runs paint each pen color and an unstyled mesh stays dark ink', () async {
    final mesh = triangles([0, 0, 30, 0, 0, 30, 34, 34, 64, 34, 34, 64]);
    var data = await pixels((canvas) => drawMesh(canvas, mesh,
      styles: [run(0xFFD93025, 0, 3), run(0xFF1E64E8, 3, 3)]));
    expect(rgb(data, 2, 2), 0xD93025);
    expect(rgb(data, 36, 36), 0x1E64E8);
    data = await pixels((canvas) => drawMesh(canvas, mesh, styles: const []));
    expect(rgb(data, 2, 2), 0x202020);
    expect(rgb(data, 36, 36), 0x202020);
  });

  for (final overlap in HighlighterOverlap.values) {
    test('one highlighter stroke tints evenly where it overlaps itself and keeps ink dark (${overlap.name})',
        () async {
      final overlapping = triangles([0, 0, 64, 0, 0, 64, 0, 0, 64, 0, 64, 64]);
      final data = await pixels((canvas) {
        paper(canvas);
        drawMesh(canvas, overlapping, styles: [run(0xFFF5C518, 0, 6, highlighter: true)], overlap: overlap);
      });
      final tint = highlighterInk(0xFFF5C518).toARGB32() & 0xffffff;
      expect(rgb(data, 20, 4), tint, reason: 'inside both triangles');
      expect(rgb(data, 4, 34), tint, reason: 'inside the first triangle only');
      expect(rgb(data, 60, 34), tint, reason: 'inside the second triangle only');
      final ink = rgb(data, 8, 24);
      expect([ink >> 16, ink >> 8 & 0xff, ink & 0xff].every((c) => c <= 0x20), isTrue,
        reason: 'ink under the highlight stays at least as dark: ${ink.toRadixString(16)}');
    });
  }

  test('two highlighter strokes darken where they cross only when set to get darker', () async {
    final mesh = triangles([0, 0, 64, 0, 0, 64, 0, 0, 64, 0, 64, 64]);
    final tint = highlighterInk(0xFFF5C518).toARGB32() & 0xffffff;
    for (final overlap in HighlighterOverlap.values) {
      final data = await pixels((canvas) {
        paper(canvas);
        drawMesh(canvas, mesh, overlap: overlap, styles: [
          run(0xFFF5C518, 0, 3, highlighter: true), run(0xFFF5C518, 3, 3, highlighter: true)]);
      });
      expect(rgb(data, 4, 34), tint, reason: '${overlap.name}: one stroke');
      if (overlap == HighlighterOverlap.blend) {
        expect(rgb(data, 20, 4), tint, reason: 'blend: overlap stays even');
      } else {
        expect(rgb(data, 20, 4), isNot(tint), reason: 'darken: overlap is darker');
      }
      final ink = rgb(data, 8, 24);
      expect([ink >> 16, ink >> 8 & 0xff, ink & 0xff].every((c) => c <= 0x20), isTrue,
        reason: '${overlap.name}: ink under two highlights stays dark');
    }
  });

  test('live ink uses the active style', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final mesh = triangles([0, 0, 64, 0, 0, 64, 0, 0, 64, 0, 64, 64]);
    final frame = FrameOut(
      tiles: [],
      activeMesh: mesh,
      activeStyle: run(0xFF38BDF8, 0, 6, highlighter: true),
      activeTransform: const Transform(scale: 1, translateX: 0, translateY: 0),
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    final data = await pixels((canvas) {
      paper(canvas);
      pictures.paint(canvas, frame);
    });
    expect(rgb(data, 4, 4), highlighterInk(0xFF38BDF8).toARGB32() & 0xffffff);
  });

  test('painting without selection chrome keeps selected ink and drops the box and handles', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final ink = triangles([-24, -6, -18, -6, -24, 6, -18, -6, -18, 6, -24, 6]);
    final frame = FrameOut(
      tiles: [],
      activeMesh: triangles([]),
      selection: SelectionOut(
        outline: Float32List.fromList([4, 4, 60, 4, 60, 60, 4, 60]),
        bounds: Float32List.fromList([4, 4, 60, 60]),
        mesh: ink,
        styles: [run(0xFF202020, 0, 6)],
        pivot: Float32List.fromList([32, 32]),
        scale: 1,
        angle: 0,
        moved: Float32List.fromList([0, 0]),
      ),
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    pictures.update(frame);
    void white(ui.Canvas canvas) =>
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
    int marksOutsideInk(ByteData data) => [
      for (var y = 0; y < 64; y++)
        for (var x = 0; x < 64; x++)
          if ((x < 7 || x > 15 || y < 25 || y > 39) && rgb(data, x, y) != 0xffffff) 1,
    ].length;

    final screen = await pixels((canvas) { white(canvas); pictures.paint(canvas, frame); });
    final export = await pixels((canvas) { white(canvas); pictures.paint(canvas, frame, selectionChrome: false); });
    expect(rgb(screen, 11, 32), 0x202020);
    expect(rgb(export, 11, 32), 0x202020, reason: 'selected ink stays in the export');
    expect(marksOutsideInk(screen), greaterThan(100), reason: 'the screen shows the box and handles');
    expect(marksOutsideInk(export), 0, reason: 'the export has no box, outline or handles');
  });

  test('overlapping lasso fill uses even-odd rule so overlapping loops cancel their tint', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final frame = FrameOut(
      tiles: [],
      activeMesh: triangles([]),
      selection: SelectionOut(
        outline: Float32List.fromList([
          4, 4, 60, 4, 60, 60, 4, 60, 4, 18,
          46, 18, 46, 46, 18, 46, 18, 18, 4, 18,
        ]),
        bounds: Float32List(0),
        mesh: triangles([]),
        styles: const [],
        pivot: Float32List(0),
        scale: 1,
        angle: 0,
        moved: Float32List.fromList([0, 0]),
      ),
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    pictures.update(frame);
    final data = await pixels((canvas) {
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
      pictures.paint(canvas, frame);
    });
    expect(rgb(data, 32, 10), isNot(0xffffff), reason: 'covered once is tinted');
    expect(rgb(data, 32, 32), 0xffffff, reason: 'overlapped loop cancels tint');
    expect(rgb(data, 1, 1), 0xffffff, reason: 'outside stays white');
  });
}
