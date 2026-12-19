import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';

Mesh triangles(List<double> positions) => Mesh(
  vertices: Float32List.fromList(positions),
  indices: Uint32List.fromList(List.generate(positions.length ~/ 2, (i) => i)),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

FrameOut tileFrame(Mesh? mesh, {double scale = 1, double x = 0}) => FrameOut(floatingEmbeds: const [],
  pinnedEmbeds: const [],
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
  outlineStart: 0, outlineCount: 0, outlinePointStart: 0,
  bounds: Float32List.fromList([0, 0, 64, 64]));

/// White paper with a dark ink bar across rows 20 to 27.
void paper(ui.Canvas canvas) {
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
  canvas.drawRect(const ui.Rect.fromLTWH(0, 20, 64, 8), ui.Paint()..color = const ui.Color(0xff202020));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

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

    final empty = FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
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
    final frame = FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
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
    final frame = FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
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
    final frame = FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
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
        hasEmbed: false,
        hasInk: true,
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

  test('a selection holding an image has no rotate handle', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    Future<int> marksAbove(bool hasEmbed) async {
      final frame = FrameOut(floatingEmbeds: const [],
        pinnedEmbeds: const [],
        tiles: [],
        activeMesh: triangles([]),
        selection: SelectionOut(
          outline: Float32List(0),
          bounds: Float32List.fromList([12, 52, 52, 62]),
          styles: const [],
          pivot: Float32List(0),
          scale: 1,
          angle: 0,
          moved: Float32List(0),
          hasEmbed: hasEmbed,
          hasInk: true,
        ),
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      final data = await pixels((canvas) {
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
        pictures.paint(canvas, frame);
      });
      return [
        for (var y = 0; y < 40; y++)
          for (var x = 0; x < 64; x++)
            if (rgb(data, x, y) != 0xffffff) 1,
      ].length;
    }

    expect(await marksAbove(false), greaterThan(0));
    expect(await marksAbove(true), 0);
  });

  test('overlapping lasso fill uses even-odd rule so overlapping loops cancel their tint', () async {
    final pictures = TilePictures();
    addTearDown(pictures.dispose);
    final frame = FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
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
        hasEmbed: false,
        hasInk: true,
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

  Future<ByteData> raster(int w, int h, void Function(ui.Canvas) draw) async {
    final recorder = ui.PictureRecorder();
    draw(ui.Canvas(recorder));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w, h);
    final data = (await image.toByteData())!;
    image.dispose();
    picture.dispose();
    return data;
  }

  int pixelRgb(ByteData data, int w, int x, int y) {
    final i = (y * w + x) * 4;
    return data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
  }

  void drawRealStroke(List<ui.Offset> pts, {int stepUs = 8000, int baseT = 0}) {
    final id = BigInt.one;
    pointerDown(id: id, x: pts.first.dx, y: pts.first.dy, tUs: BigInt.from(baseT));
    for (var i = 1; i < pts.length; i++) {
      pointerMove(id: id, x: pts[i].dx, y: pts[i].dy, tUs: BigInt.from(baseT + i * stepUs));
    }
    pointerUp(id: id, tUs: BigInt.from(baseT + pts.length * stepUs));
  }

  test('anti-aliased stroke paths soften diagonal edges and stay continuous at 0.25x zoom', () async {
    newCanvas();
    frame(width: 128, height: 128, frameIntervalUs: BigInt.from(16667));
    setTool(tool: Tool.draw);
    setPenStyle(color: 0xFF202020, widthPx: 3.0);
    final pts = [
      for (var i = 0; i <= 12; i++)
        ui.Offset(16.0 + i * 8.0, 16.0 + i * 7.5 + math.sin(i * 0.4) * 6.0),
    ];
    drawRealStroke(pts);

    final f1 = frame(width: 128, height: 128, frameIntervalUs: BigInt.from(16667));
    final pictures = TilePictures()..viewport = const ui.Size(128, 128);
    addTearDown(pictures.dispose);
    pictures.update(f1);
    final data1x = await raster(128, 128, (canvas) => pictures.paint(canvas, f1));
    final bgR = (pixelRgb(data1x, 128, 0, 0) >> 16) & 0xff;

    var aaEdgePixels = 0;
    for (var y = 0; y < 128; y++) {
      for (var x = 0; x < 128; x++) {
        final r = (pixelRgb(data1x, 128, x, y) >> 16) & 0xff;
        if (r > 0x20 && r < bgR) aaEdgePixels++;
      }
    }
    expect(aaEdgePixels, greaterThan(40), reason: 'drawPath anti-aliases stroke edges');

    // Confirm legacy drawVertices (empty outlineCounts) on the exact same tile lacks edge AA.
    final tile = f1.tiles.single;
    final rawMesh = Mesh(
      vertices: tile.changedMesh!.vertices,
      indices: tile.changedMesh!.indices,
      outlinePoints: Float32List(0),
      outlineCounts: Uint32List(0),
    );
    final dataRaw = await raster(128, 128, (canvas) {
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 128, 128), ui.Paint()..color = const ui.Color(0xffffffff));
      canvas.save();
      canvas.translate(tile.transform.translateX, tile.transform.translateY);
      canvas.scale(tile.transform.scale);
      drawMesh(canvas, rawMesh, styles: tile.changedStyles);
      canvas.restore();
    });
    var rawAaPixels = 0;
    for (var y = 0; y < 128; y++) {
      for (var x = 0; x < 128; x++) {
        final r = (pixelRgb(dataRaw, 128, x, y) >> 16) & 0xff;
        if (r > 0x20 && r < 0xFF) rawAaPixels++;
      }
    }
    expect(rawAaPixels, 0, reason: 'legacy drawVertices produces zero anti-aliased edge pixels');

    zoomAt(x: 64, y: 64, factor: 0.25);
    final fZoom = frame(width: 128, height: 128, frameIntervalUs: BigInt.from(16667));
    pictures.update(fZoom);
    final dataZoom = await raster(128, 128, (canvas) => pictures.paint(canvas, fZoom));
    final zoomBgR = (pixelRgb(dataZoom, 128, 0, 0) >> 16) & 0xff;
    var columnsCovered = 0;
    for (var x = 54; x <= 74; x++) {
      var hasInk = false;
      for (var y = 40; y < 90; y++) {
        final r = (pixelRgb(dataZoom, 128, x, y) >> 16) & 0xff;
        if (r < zoomBgR - 10) {
          hasInk = true;
          break;
        }
      }
      if (hasInk) columnsCovered++;
    }
    expect(columnsCovered, 21, reason: 'all 21 columns along 0.25x stroke stay continuous with zero gaps');
  });

  test('tight 20 px highlighter U-turn has uniform tint with zero bowtie pinholes', () async {
    for (final overlap in HighlighterOverlap.values) {
      newCanvas();
      frame(width: 128, height: 128, frameIntervalUs: BigInt.from(16667));
      setTool(tool: Tool.highlight);
      setHighlighterStyle(color: 0xFFF5C518, widthPx: 20.0);
      final pts = <ui.Offset>[
        for (var i = 0; i <= 40; i++) ui.Offset(44.0 + i * 0.5, 64.0),
        for (var i = 1; i <= 40; i++) ui.Offset(64.0 - i * 0.5, 64.5),
      ];
      drawRealStroke(pts);

      final f = frame(width: 128, height: 128, frameIntervalUs: BigInt.from(16667));
      final tile = f.tiles.single;
      final pictures = TilePictures()
        ..viewport = const ui.Size(128, 128)
        ..overlap = overlap;
      addTearDown(pictures.dispose);
      final data = await raster(128, 128, (canvas) {
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 128, 128), ui.Paint()..color = const ui.Color(0xffffffff));
        canvas.save();
        canvas.translate(tile.transform.translateX, tile.transform.translateY);
        canvas.scale(tile.transform.scale);
        drawMesh(canvas, tile.changedMesh!, styles: tile.changedStyles, overlap: overlap);
        canvas.restore();
      });
      final expected = highlighterInk(0xFFF5C518).toARGB32() & 0xffffff;
      for (var x = 48; x <= 68; x++) {
        for (var y = 60; y <= 68; y++) {
          expect(
            pixelRgb(data, 128, x, y),
            expected,
            reason: '${overlap.name} U-turn interior pixel ($x, $y) must stay uniformly tinted',
          );
        }
      }
    }
  });

  test('benchmark: TilePictures update and paint across 200 strokes (10000 points)', () async {
    newCanvas();
    frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667));
    setTool(tool: Tool.draw);
    setPenStyle(color: 0xFF202020, widthPx: 3.0);
    var t = 0;
    for (var s = 0; s < 200; s++) {
      final y0 = 20.0 + (s % 40) * 18.0;
      final x0 = 20.0 + (s ~/ 40) * 180.0;
      final pts = [
        for (var i = 0; i < 50; i++)
          ui.Offset(x0 + i * 3.0, y0 + math.sin(i * 0.35 + s) * 6.0),
      ];
      drawRealStroke(pts, baseT: t);
      t += 500000;
    }

    final frameWatch = Stopwatch()..start();
    final f = frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667));
    frameWatch.stop();

    final pictures = TilePictures()..viewport = const ui.Size(1000, 800);
    addTearDown(pictures.dispose);

    final updateWatch = Stopwatch()..start();
    pictures.update(f);
    updateWatch.stop();

    final paintWatch = Stopwatch()..start();
    final img1 = await raster(1000, 800, (canvas) => pictures.paint(canvas, f));
    paintWatch.stop();
    expect(img1.lengthInBytes, 1000 * 800 * 4);

    final f2 = frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667));
    final replayWatch = Stopwatch()..start();
    pictures.update(f2);
    final img2 = await raster(1000, 800, (canvas) => pictures.paint(canvas, f2));
    replayWatch.stop();
    expect(img2.lengthInBytes, 1000 * 800 * 4);

    debugPrint(
      'BENCHMARK drawPath (200 strokes / 10000 pts): '
      'core=${frameWatch.elapsedMicroseconds / 1000.0}ms, '
      'update=${updateWatch.elapsedMicroseconds / 1000.0}ms, '
      'paint1k=${paintWatch.elapsedMicroseconds / 1000.0}ms, '
      'replay1k=${replayWatch.elapsedMicroseconds / 1000.0}ms',
    );
    expect(updateWatch.elapsedMilliseconds, lessThan(2000));
  });

  group('screen paints reuse images', () {
    const white = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xFFFFFFFF,
      basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
      lineColor: 0xFFD6DCE6, imageCoverFit: true);
    final ink = triangles([2, 2, 12, 2, 2, 12, 40, 40, 60, 40, 40, 60]);

    FrameOut settled(Mesh? mesh, {double x = 0}) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
      tiles: [VisibleTile(id: BigInt.one, transform: Transform(scale: 1, translateX: x, translateY: 0),
        changedMesh: mesh, bounds: Float32List(4))],
      activeMesh: triangles([]),
      infinitePaper: white,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

    List<int> rows(ByteData data, int size) => [
      for (var i = 0; i < size * 64 * 4; i++) if (i % (64 * 4) < size * 4) data.getUint8(i),
    ];

    test('settled ink comes from one image matching the vectors until what it shows changes', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      var frame = settled(ink);
      pictures.update(frame);
      Future<ByteData> screen() => pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));

      final vectors = await screen();
      expect(alpha(vectors, 45, 45), 255, reason: 'the first paint draws vectors, beyond the viewport too');
      final baked = await screen();
      expect(alpha(baked, 45, 45), 0, reason: 'the second matching paint draws one viewport-sized image');
      expect(rows(baked, 32), rows(vectors, 32), reason: 'the image matches the vectors pixel for pixel');
      expect(alpha(await screen(), 45, 45), 0);
      expect(alpha(await pixels((canvas) => pictures.paint(canvas, frame)), 45, 45), 255,
        reason: 'exports and other paints without a pixel ratio never use the image');

      frame = settled(null, x: 1);
      pictures.update(frame);
      expect(alpha(await screen(), 45, 45), 255, reason: 'moved ink drops the image');
      expect(alpha(await screen(), 45, 45), 0);
      frame = settled(triangles([14, 14, 28, 14, 14, 28, 40, 40, 60, 40, 40, 60]), x: 1);
      pictures.update(frame);
      expect(alpha(await screen(), 45, 45), 255,
        reason: 'with every tile rebuilt nothing shows the camera stood still, so vectors first');
      final rebuilt = await screen();
      expect(alpha(rebuilt, 45, 45), 0);
      expect(alpha(rebuilt, 17, 17), 255, reason: 'the new image holds the new ink');
      expect(rows(rebuilt, 32), rows(await pixels((canvas) => pictures.paint(canvas, frame)), 32));
      pictures.overlap = HighlighterOverlap.darken;
      expect(alpha(await screen(), 45, 45), 255, reason: 'a new highlighter overlap drops the image');
      expect(alpha(await screen(), 45, 45), 0);
      pictures.viewport = const ui.Size(32, 33);
      expect(alpha(await screen(), 45, 45), 255, reason: 'a resized viewport drops the image');
    });

    test('a rebuilt tile recentered under a still camera is baked at once, a moved camera is not', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      FrameOut two({Mesh? first, double firstX = 0, double secondX = 0, bool second = false}) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
        tiles: [
          VisibleTile(id: BigInt.one, transform: Transform(scale: 1, translateX: firstX, translateY: 0),
            changedMesh: first, bounds: Float32List(4)),
          VisibleTile(id: BigInt.two, transform: Transform(scale: 1, translateX: secondX, translateY: 0),
            changedMesh: second ? triangles([40, 40, 60, 40, 40, 60]) : null, bounds: Float32List(4)),
        ],
        activeMesh: triangles([]),
        infinitePaper: white,
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      Future<ByteData> screen(FrameOut frame) => pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));

      var frame = two(first: triangles([2, 2, 12, 2, 2, 12]), second: true);
      pictures.update(frame);
      await screen(frame);
      expect(alpha(await screen(frame), 45, 45), 0);
      frame = two(first: triangles([-3, -3, 7, -3, -3, 7]), firstX: 5);
      pictures.update(frame);
      final baked = await screen(frame);
      expect(alpha(baked, 45, 45), 0, reason: 'the camera stood still, so the new ink is baked in this paint');
      expect(alpha(baked, 3, 3), 255);
      frame = two(first: triangles([-3, -3, 7, -3, -3, 7]), firstX: 7, secondX: 2);
      pictures.update(frame);
      expect(alpha(await screen(frame), 47, 45), 255, reason: 'a tile that kept its mesh moved: vectors until it stops');
    });

    test('at two device pixels per logical pixel the image matches the vectors', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      final frame = settled(triangles([2.25, 3.5, 29.75, 6.1, 5.3, 30.9]));
      pictures.update(frame);
      Future<ByteData> screen() =>
        pixels((canvas) => pictures.paint(canvas..scale(2), frame, pixelRatio: 2));
      final vectors = await screen();
      await screen();
      expect(rows(await screen(), 64), rows(vectors, 64));
    });

    test('a moved selection is drawn from one image shifted by whole device pixels', () async {
      final pictures = TilePictures()..viewport = const ui.Size(64, 64);
      addTearDown(pictures.dispose);
      FrameOut dragged(double dx, {Mesh? mesh, double angle = 0}) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
        tiles: [],
        activeMesh: triangles([]),
        selection: SelectionOut(hasEmbed: false, hasInk: true,
          outline: Float32List(0),
          bounds: Float32List.fromList([4, 4, 40, 40]),
          mesh: mesh,
          styles: [run(0xFF202020, 0, 6)],
          pivot: Float32List.fromList([32, 32]),
          scale: 1,
          angle: angle,
          moved: Float32List.fromList([dx, 0]),
        ),
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      final bar = triangles([-24, -6, -18, -6, -24, 6, -18, -6, -18, 6, -24, 6]);
      void paper(ui.Canvas canvas) =>
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
      Future<ByteData> paint(FrameOut frame, double? ratio) => pixels((canvas) {
        paper(canvas);
        pictures.paint(canvas, frame, selectionChrome: false, pixelRatio: ratio);
      });

      var frame = dragged(0, mesh: bar);
      pictures.update(frame);
      expect(rows(await paint(frame, 1), 64), rows(await paint(frame, null), 64));
      frame = dragged(5.4);
      pictures.update(frame);
      final whole = dragged(5);
      expect(rows(await paint(frame, 1), 64), rows(await paint(whole, null), 64),
        reason: 'the image lands on the nearest whole pixel');
      frame = dragged(5.4, angle: 0.3);
      pictures.update(frame);
      expect(rgb(await paint(frame, 1), 13, 32), rgb(await paint(frame, null), 13, 32),
        reason: 'a turned selection is drawn from vectors');
    });

    test('a moved selection image follows pixel ratio, viewport and pivot changes mid-drag', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      FrameOut dragged({Mesh? mesh, double pivotX = 16}) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
        tiles: [],
        activeMesh: triangles([]),
        selection: SelectionOut(hasEmbed: false, hasInk: true,
          outline: Float32List(0),
          bounds: Float32List.fromList([3, 3, 20, 20]),
          mesh: mesh,
          styles: [run(0xFF202020, 0, 3)],
          pivot: Float32List.fromList([pivotX, 16]),
          scale: 1,
          angle: 0,
          moved: Float32List.fromList([2, 1]),
        ),
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      Future<List<int>> paint(FrameOut frame, double ratio, {required bool image}) async => rows(
        await pixels((canvas) {
          canvas.scale(ratio);
          canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 32, 32), ui.Paint()..color = const ui.Color(0xffffffff));
          pictures.paint(canvas, frame, selectionChrome: false, pixelRatio: image ? ratio : null);
        }), 64);

      var frame = dragged(mesh: triangles([-12.25, -12.5, 1.75, -9.5, -10.5, 2.25]));
      pictures.update(frame);
      expect(await paint(frame, 1, image: true), await paint(frame, 1, image: false));
      expect(pictures.debugImageBytes, greaterThan(0), reason: 'the drag image is in use');
      frame = dragged();
      pictures.update(frame);
      expect(await paint(frame, 2, image: true), await paint(frame, 2, image: false),
        reason: 'a new pixel ratio mid-drag remakes the image at that ratio');
      pictures.viewport = const ui.Size(30, 32);
      expect(await paint(frame, 2, image: true), await paint(frame, 2, image: false),
        reason: 'a resized viewport remakes the image');
      expect(pictures.debugImageBytes, 60 * 64 * 4, reason: 'the image is sized to the new viewport');
      frame = dragged(pivotX: 18);
      pictures.update(frame);
      expect(await paint(frame, 2, image: true), await paint(frame, 2, image: false),
        reason: 'a new pivot remakes the image');
    });

    VisibleTile placed(int id, {Mesh? mesh, double x = 0, List<StyleRun>? styles}) => VisibleTile(
      id: BigInt.from(id), transform: Transform(scale: 1, translateX: x, translateY: 0),
      changedMesh: mesh, changedStyles: styles, bounds: Float32List(4));
    FrameOut scene(List<VisibleTile> tiles, {SelectionOut? selection}) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
      tiles: tiles,
      activeMesh: triangles([]),
      infinitePaper: white,
      selection: selection,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    SelectionOut lifting({List<VisibleTile>? lifted, double dx = 0, double angle = 0}) => SelectionOut(hasEmbed: false, hasInk: true,
      outline: Float32List(0),
      bounds: Float32List.fromList([4, 4, 26, 26]),
      lifted: lifted,
      pivot: Float32List.fromList([16, 16]),
      scale: 1,
      angle: angle,
      moved: Float32List.fromList([dx, 0]),
    );
    final base = triangles([2, 2, 12, 2, 2, 12, 40, 40, 60, 40, 40, 60]);
    Mesh added(double y) => triangles([20, y, 30, y, 20, y + 10, 44, y, 60, y, 44, y + 16]);

    test('pen ink added above unchanged ink is baked alone over the kept image, a highlighter is not', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      Future<ByteData> screen(FrameOut frame) => pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));
      Future<ByteData> vectors(FrameOut frame) => pixels((canvas) => pictures.paint(canvas, frame));
      const one = 32 * 32 * 4;

      var frame = scene([placed(1, mesh: base)]);
      pictures.update(frame);
      await screen(frame);
      await screen(frame);
      final made = pictures.debugImagesMade;
      final drawn = pictures.debugTilesDrawnToImages + 1;
      frame = scene([placed(1), placed(2, mesh: added(2))]);
      pictures.update(frame);
      final split = await screen(frame);
      expect(pictures.debugImagesMade, made + 1, reason: 'only the new ink is drawn, the kept image is not redrawn');
      expect(pictures.debugImageBytes, 2 * one);
      expect(alpha(split, 45, 45), 0, reason: 'the old ink comes from its image');
      expect(alpha(split, 50, 4), 0, reason: 'the new ink comes from its own image');
      expect(rows(split, 32), rows(await vectors(frame), 32));
      frame = scene([placed(1), placed(2), placed(3, mesh: added(14))]);
      pictures.update(frame);
      expect(rows(await screen(frame), 32), rows(await vectors(frame), 32));
      expect(pictures.debugImagesMade, made + 3,
        reason: 'more ink on top: both images are joined into one and the new ink gets its own');
      expect(pictures.debugTilesDrawnToImages, drawn + 1, reason: 'of the tiles only the new one is drawn again');
      expect(pictures.debugImageBytes, 2 * one);

      frame = scene([placed(1), placed(2), placed(3),
        placed(4, mesh: triangles([4, 20, 28, 20, 4, 30]), styles: [run(0xFFFFD600, 0, 3, highlighter: true)])]);
      pictures.update(frame);
      final highlighted = await screen(frame);
      expect(pictures.debugImageBytes, one, reason: 'a highlighter blends with the ink below it, so one image');
      expect(rows(highlighted, 32), rows(await vectors(frame), 32));
    });

    test('new ink over bare paper waits for the camera to stop before it is baked', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      Future<ByteData> screen(FrameOut frame) => pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));
      var frame = scene([]);
      pictures.update(frame);
      await screen(frame);
      await screen(frame);
      final made = pictures.debugImagesMade;
      for (final x in [0.0, 1.0, 2.0]) {
        frame = scene([placed(1, mesh: x == 0 ? base : null, x: x)]);
        pictures.update(frame);
        expect(alpha(await screen(frame), 45, 45), 255, reason: 'moving at $x: vectors');
      }
      expect(pictures.debugImagesMade, made);
      final still = await screen(frame);
      expect(pictures.debugImagesMade, made + 1);
      expect(rows(still, 32), rows(await pixels((canvas) => pictures.paint(canvas, frame)), 32));
    });

    test('fully captured ink pans by whole device pixels without another raster pass', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      final square = Mesh(vertices: Float32List(0), indices: Uint32List(0),
        outlinePoints: Float32List.fromList([4, 4, 10, 4, 10, 10, 4, 10]),
        outlineCounts: Uint32List.fromList([4]));
      Future<void> check(FrameOut frame) async {
        pictures.update(frame);
        final actual = await pixels((c) => pictures.paint(c..scale(2), frame, pixelRatio: 2));
        final expected = await pixels((c) => pictures.paint(c..scale(2), frame));
        expect(rows(actual, 64), rows(expected, 64));
      }
      final initial = scene([placed(1, mesh: square)]);
      await check(initial);
      await check(scene([placed(1)]));
      await check(scene([placed(1), placed(2, mesh: square, x: 12)]));
      final made = pictures.debugImagesMade;
      for (final x in [0.5, 1.5, 1.5, -6.0, 0.0]) {
        await check(scene([placed(1, x: x), placed(2, x: x + 12)]));
        expect(pictures.debugImageBytes, 2 * 64 * 64 * 4);
        expect(pictures.debugImagesMade, made);
      }
      await check(scene([placed(1, x: 0.25), placed(2, x: 12.25)]));
      expect(pictures.debugImageBytes, 0);
      await check(scene([placed(1, x: 0.25), placed(2, x: 12.25)]));
      final drawn = pictures.debugTilesDrawnToImages;
      await check(scene([placed(1, x: 1.25), placed(2, x: 13.25)]));
      await check(scene([placed(1, x: 1.25), placed(2, x: 13.25), placed(3, mesh: square, x: 20)]));
      expect(pictures.debugTilesDrawnToImages, drawn + 1);
      await check(scene([
        VisibleTile(id: BigInt.one, transform: const Transform(scale: 2, translateX: 1.25, translateY: 0),
          bounds: Float32List(4)),
        placed(2, x: 13.25),
        placed(3, x: 20),
      ]));
      expect(pictures.debugImageBytes, 0, reason: 'one changed scale invalidates the entire capture');
      await check(scene([placed(1, x: -7)]));
      await check(scene([placed(1, x: -7)]));
      await check(scene([placed(1)]));
      expect(pictures.debugImageBytes, 0, reason: 'the original crop left part of the square outside');
    });

    test('a zoom reversal reuses the exact starting raster and settling replaces it once', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      final square = Mesh(vertices: Float32List(0), indices: Uint32List(0),
        outlinePoints: Float32List.fromList([4, 4, 10, 4, 10, 10, 4, 10]),
        outlineCounts: Uint32List.fromList([4]));
      Future<void> zoom(double scale, {Mesh? mesh}) async {
        final frame = scene([VisibleTile(id: BigInt.one,
          transform: Transform(scale: scale, translateX: 0, translateY: 0),
          changedMesh: mesh, bounds: Float32List(4))]);
        pictures.update(frame);
        final actual = await pixels((c) => pictures.paint(c, frame, pixelRatio: 1));
        final expected = await pixels((c) => pictures.paint(c, frame));
        expect(rows(actual, 32), rows(expected, 32));
      }
      await zoom(1, mesh: square);
      await zoom(1);
      for (final scale in [1.5, 2.0, 1.5, 1.0, 1.0, 2.0]) {
        await zoom(scale);
        expect(pictures.debugImageBytes, 32 * 32 * 4);
        expect(pictures.debugImagesMade, 1);
      }
      await zoom(2);
      expect(pictures.debugImagesMade, 2);
      await zoom(1, mesh: triangles([12, 12, 20, 12, 12, 20]));
      expect(pictures.debugImageBytes, 0);
    });

    test('dense transparent ink follows one affine zoom over live paper then settles to exact vectors', () async {
      final pictures = TilePictures()..viewport = const ui.Size(64, 64);
      addTearDown(pictures.dispose);
      const grid = PaperSpecOut(pattern: PaperPattern.grid, paperColor: 0xFFFFFFFF,
        basePattern: PaperPattern.grid, spacingMm: 8, marginEnabled: false, marginMm: 25,
        lineColor: 0xFFD6DCE6, imageCoverFit: true);
      final mesh = Mesh(vertices: Float32List(0), indices: Uint32List(0),
        outlinePoints: Float32List.fromList([
          for (var i = 0; i < 257; i++) ...[4.0, 4.0, 10.0, 4.0, 10.0, 10.0, 4.0, 10.0],
        ]), outlineCounts: Uint32List.fromList(List.filled(257, 4)));
      final tint = StyleRun(color: 0x80000000, isHighlighter: false, indexStart: 0, indexCount: 0,
        outlineStart: 0, outlineCount: 257, outlinePointStart: 0, bounds: Float32List(0));
      var previews = 0;
      Future<void> paint(double scale, {bool record = false, bool append = false, double drift = 0,
          bool preview = false, bool omitLast = false}) async {
        final frame = FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [], tiles: [
          for (var i = 0; i < (omitLast ? 1 : 2); i++)
            VisibleTile(id: BigInt.from(i), transform: Transform(scale: scale,
              translateX: i * (12 * scale + drift), translateY: 0),
              changedMesh: record || (append && i == 1) ? mesh : null,
              changedStyles: record || (append && i == 1) ? [tint] : null, bounds: Float32List(4)),
        ], activeMesh: triangles([]), infinitePaper: grid,
          infinitePattern: InfinitePatternFrame(coarseSpacingPx: 24 * scale, fineSpacingPx: 6 * scale,
            fineAlpha: 0.35, phaseXPx: 3 * scale, phaseYPx: 2 * scale),
          spaceKind: SpaceKind.infinite, pages: const [], activePageIndex: 0, pageCount: 0);
        pictures.update(frame);
        final actual = await pixels((c) => pictures.paint(c, frame, pixelRatio: 1));
        final expected = await pixels((c) => pictures.paint(c, frame));
        if (preview) previews++;
        expect(pictures.debugZoomFrames, previews);
        if (!preview) {
          expect(rows(actual, 64), rows(expected, 64));
        } else {
          final middle = (7 * scale).round();
          expect(rgb(actual, middle, middle), rgb(expected, middle, middle));
          expect(rgb(actual, middle, middle), isNot(0xFFFFFF));
          if (!omitLast) expect(rgb(actual, 38, 14), rgb(expected, 38, 14));
          for (var x = 0; x < 64; x++) {
            expect(rgb(actual, x, 53), rgb(expected, x, 53));
          }
        }
      }
      await paint(1, record: true, omitLast: true);
      await paint(1, omitLast: true);
      await paint(1, append: true);
      expect(pictures.debugImageBytes, 2 * 64 * 64 * 4);
      await paint(1.5, drift: 2);
      await paint(2, preview: true);
      final made = pictures.debugImagesMade;
      await paint(2);
      expect(pictures.debugImagesMade, made + 1, reason: 'the first unchanged frame replaces the preview');
      await paint(4.5, omitLast: true, preview: true);
      await paint(1, omitLast: true);
      await paint(1, record: true, drift: 46);
      await paint(1, drift: 46);
      await paint(0.75, drift: 34.5);
      await paint(1.5, record: true);
    });

    test('a pan after ink was baked on top makes no image until the camera stops, then one', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      Future<ByteData> screen(FrameOut frame) => pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));
      var frame = scene([placed(1, mesh: base)]);
      pictures.update(frame);
      await screen(frame);
      await screen(frame);
      frame = scene([placed(1), placed(2, mesh: added(2))]);
      pictures.update(frame);
      await screen(frame);
      final made = pictures.debugImagesMade;
      final drawn = pictures.debugTilesDrawnToImages;
      for (final x in [1.0, 2.0, 3.0]) {
        frame = scene([placed(1, x: x), placed(2, x: x)]);
        pictures.update(frame);
        expect(alpha(await screen(frame), 45 + x.toInt(), 45), 255, reason: 'panning at $x: vectors');
        expect(pictures.debugImageBytes, 0, reason: 'images of the old camera are let go');
      }
      expect(pictures.debugImagesMade, made, reason: 'nothing is baked while the camera moves');
      expect(pictures.debugTilesDrawnToImages, drawn);
      final still = await screen(frame);
      expect(pictures.debugImagesMade, made + 1, reason: 'once stopped, one image holds all the ink');
      expect(pictures.debugTilesDrawnToImages, drawn + 2);
      expect(rows(still, 32), rows(await pixels((canvas) => pictures.paint(canvas, frame)), 32));
    });

    test('lifting exactly the top image moves it without drawing it again, anything else redraws', () async {
      final pictures = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(pictures.dispose);
      Future<List<int>> screen(FrameOut frame) async => rows(await pixels((canvas) {
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
        pictures.paint(canvas, frame, selectionChrome: false, pixelRatio: 1);
      }), 32);
      Future<List<int>> vectors(FrameOut frame) async => rows(await pixels((canvas) {
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
        pictures.paint(canvas, frame, selectionChrome: false);
      }), 32);

      var frame = scene([placed(1, mesh: base)]);
      pictures.update(frame);
      await screen(frame);
      await screen(frame);
      frame = scene([placed(1), placed(2, mesh: added(2))]);
      pictures.update(frame);
      await screen(frame);
      frame = scene([placed(1), placed(2), placed(3, mesh: added(14)), placed(4, mesh: added(20))]);
      pictures.update(frame);
      final atRest = await screen(frame);
      final made = pictures.debugImagesMade;
      frame = scene([placed(1), placed(2)], selection: lifting(lifted: [placed(3), placed(4)]));
      pictures.update(frame);
      final lifted = await screen(frame);
      expect(pictures.debugImagesMade, made, reason: 'the image of the lifted tiles is the drag image');
      expect(lifted, atRest, reason: 'lifting changes nothing on screen');
      expect(lifted, await vectors(frame));
      frame = scene([placed(1), placed(2)], selection: lifting(dx: 3));
      pictures.update(frame);
      expect(await screen(frame), await vectors(frame));
      frame = scene([placed(1), placed(2)], selection: lifting(dx: 3, angle: 0.4));
      pictures.update(frame);
      expect(await screen(frame), await vectors(frame), reason: 'turned, the kept tiles draw as vectors');
      expect(pictures.debugImagesMade, made);

      frame = scene([placed(1), placed(2), placed(3, mesh: added(14), x: 3), placed(4, mesh: added(20), x: 3)]);
      pictures.update(frame);
      expect(await screen(frame), await vectors(frame), reason: 'dropped, the tiles come back');
      frame = scene([placed(1), placed(2), placed(3, x: 3), placed(4, x: 3)]);
      pictures.update(frame);
      await screen(frame);

      frame = scene([placed(1), placed(2), placed(3, x: 3)], selection: lifting(lifted: [placed(4, x: 3)]));
      pictures.update(frame);
      final part = pictures.debugImagesMade;
      expect(await screen(frame), await vectors(frame));
      expect(pictures.debugImagesMade, part + 2, reason: 'part of the top image: both images are redrawn');
      frame = scene([placed(1), placed(2), placed(3, x: 3), placed(4, x: 3)]);
      pictures.update(frame);
      await screen(frame);
      frame = scene([placed(1), placed(2)], selection: lifting(lifted: [placed(3, x: 4), placed(4, x: 4)]));
      pictures.update(frame);
      final moved = pictures.debugImagesMade;
      expect(await screen(frame), await vectors(frame));
      expect(pictures.debugImagesMade, greaterThan(moved), reason: 'lifted where they were not baked: drawn again');
    });

    test('windows too large for one offscreen image draw vectors instead', () async {
      const huge = ui.Size(5000, 3000);
      final pictures = TilePictures()..viewport = huge;
      addTearDown(pictures.dispose);
      final frame = FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
        tiles: [VisibleTile(id: BigInt.one, transform: Transform(scale: 1, translateX: 0, translateY: 0),
          changedMesh: triangles([2, 2, 12, 2, 2, 12]), bounds: Float32List(4))],
        activeMesh: triangles([]),
        infinitePaper: white,
        selection: SelectionOut(hasEmbed: false, hasInk: true,
          outline: Float32List(0),
          bounds: Float32List.fromList([20, 20, 40, 40]),
          mesh: triangles([-8, -8, 8, -8, -8, 8]),
          styles: [run(0xFF202020, 0, 3)],
          pivot: Float32List.fromList([30, 30]),
          scale: 1,
          angle: 0,
          moved: Float32List.fromList([3, 0]),
        ),
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      pictures.update(frame);
      for (final ratio in [2.0, 3.0]) {
        final screen = await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: ratio));
        await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: ratio));
        expect(pictures.debugImageBytes, 0, reason: '${huge * ratio} device pixels is past the cap');
        expect(alpha(screen, 4, 4), 255);
      }
      pictures.viewport = const ui.Size(1920, 1080);
      await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 2));
      await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 2));
      expect(pictures.debugImageBytes, 2 * 3840 * 2160 * 4, reason: 'a 4K screen still gets both images');
    });
    group('pinned images under cached ink', () {
      final square = Mesh(vertices: Float32List(0), indices: Uint32List(0),
        outlinePoints: Float32List.fromList([4, 4, 10, 4, 10, 10, 4, 10]),
        outlineCounts: Uint32List.fromList([4]));
      late int blue;
      late int gradient;
      setUpAll(() {
        newCanvas();
        int asset(String name, int width, int height) => registerImageAsset(
          bytes: File('test/fixtures/embeds/clean/$name').readAsBytesSync(),
          widthPx: width, heightPx: height, mimeIsJpeg: false);
        blue = asset('1x1.png', 1, 1);
        gradient = asset('opaque.png', 64, 48);
      });

      EmbedFrame image(int id, int asset, List<double> ltwh) => EmbedFrame(
        id: id, assetId: asset, rect: Float32List.fromList(ltwh), damaged: false, selected: false);
      FrameOut over(List<EmbedFrame> embeds, {Mesh? mesh, List<StyleRun>? styles}) => FrameOut(
        floatingEmbeds: const [],
        pinnedEmbeds: embeds,
        tiles: [VisibleTile(id: BigInt.one, transform: const Transform(scale: 1, translateX: 0, translateY: 0),
          changedMesh: mesh, changedStyles: styles, bounds: Float32List(4))],
        activeMesh: triangles([]),
        infinitePaper: white,
        spaceKind: SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      );
      Future<void> decoded(TilePictures pictures, List<int> assets) async {
        for (final asset in assets) {
          while (pictures.embeds.lookup(asset, 12, 1) == null) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        }
      }

      test('decode, moves, order and removal show at once over the kept pen image', () async {
        final pictures = TilePictures()..viewport = const ui.Size(32, 32);
        addTearDown(pictures.dispose);
        Future<ByteData> check(FrameOut frame, String reason) async {
          pictures.update(frame);
          final screen = await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));
          expect(rows(screen, 32), rows(await pixels((canvas) => pictures.paint(canvas, frame)), 32),
            reason: reason);
          return screen;
        }

        await check(over([], mesh: square), 'pen ink alone');
        await check(over([]), 'pen ink baked');
        expect(pictures.debugImageBytes, 32 * 32 * 4);
        final made = pictures.debugImagesMade;

        var frame = over([image(1, blue, [2, 2, 12, 12])]);
        pictures.update(frame);
        var screen = await pixels((canvas) => pictures.paint(canvas, frame, pixelRatio: 1));
        expect(rgb(screen, 3, 3), 0xffffff, reason: 'the image is still decoding');
        await decoded(pictures, [blue]);
        screen = await check(frame, 'the decoded image');
        expect(rgb(screen, 3, 3), 0x17416c, reason: 'the image shows as soon as it is decoded');
        expect(rgb(screen, 7, 7), isNot(0x17416c), reason: 'pen ink stays above the image');

        screen = await check(over([image(1, blue, [16, 14, 12, 12])]), 'a moved image');
        expect(rgb(screen, 3, 3), 0xffffff, reason: 'nothing is left where the image was');
        expect(rgb(screen, 20, 18), 0x17416c);

        frame = over([image(1, blue, [16, 14, 12, 12]), image(2, gradient, [20, 18, 12, 12])]);
        await decoded(pictures, [gradient]);
        final gradientOnTop = await check(frame, 'two images');
        final blueOnTop = await check(over([image(2, gradient, [20, 18, 12, 12]), image(1, blue, [16, 14, 12, 12])]),
          'two images reordered');
        expect(rgb(blueOnTop, 24, 22), 0x17416c, reason: 'the reordered image is drawn on top');
        expect(rgb(gradientOnTop, 24, 22), isNot(0x17416c));

        screen = await check(over([]), 'every image deleted');
        expect(rgb(screen, 24, 22), 0xffffff);
        expect(pictures.debugImagesMade, made, reason: 'image changes never redraw the pen image');
        expect(pictures.debugImageBytes, 32 * 32 * 4);
      });

      test('under ink that blends with paper, images turn the screen image off', () async {
        final pictures = TilePictures()..viewport = const ui.Size(32, 32);
        addTearDown(pictures.dispose);
        final marker = [run(0xFFFFD600, 0, 3, highlighter: true)];
        final frame = over([image(1, blue, [2, 2, 12, 12])], mesh: triangles([4, 4, 28, 4, 4, 28]), styles: marker);
        pictures.update(frame);
        await decoded(pictures, [blue]);
        final settled = over([image(1, blue, [2, 2, 12, 12])]);
        pictures.update(settled);
        for (var i = 0; i < 3; i++) {
          final screen = await pixels((canvas) => pictures.paint(canvas, settled, pixelRatio: 1));
          expect(pictures.debugImageBytes, 0, reason: 'paint $i draws the highlighter over the image from vectors');
          expect(rows(screen, 32), rows(await pixels((canvas) => pictures.paint(canvas, settled)), 32));
        }
        final moved = over([image(1, blue, [16, 14, 12, 12])]);
        pictures.update(moved);
        expect(rows(await pixels((canvas) => pictures.paint(canvas, moved, pixelRatio: 1)), 32),
          rows(await pixels((canvas) => pictures.paint(canvas, moved)), 32), reason: 'the image moves under the highlighter');
        final bare = over([]);
        pictures.update(bare);
        await pixels((canvas) => pictures.paint(canvas, bare, pixelRatio: 1));
        final cached = await pixels((canvas) => pictures.paint(canvas, bare, pixelRatio: 1));
        expect(pictures.debugImageBytes, 32 * 32 * 4, reason: 'without images the screen image returns');
        expect(rows(cached, 32), rows(await pixels((canvas) => pictures.paint(canvas, bare)), 32));
      });

      test('a zoom drawn from the pen image keeps images at their live place', () async {
        final pictures = TilePictures()..viewport = const ui.Size(64, 64);
        addTearDown(pictures.dispose);
        final dense = Mesh(vertices: Float32List(0), indices: Uint32List(0),
          outlinePoints: Float32List.fromList([
            for (var i = 0; i < 257; i++) ...[4.0, 4.0, 10.0, 4.0, 10.0, 10.0, 4.0, 10.0],
          ]), outlineCounts: Uint32List.fromList(List.filled(257, 4)));
        final tint = StyleRun(color: 0x80000000, isHighlighter: false, indexStart: 0, indexCount: 0,
          outlineStart: 0, outlineCount: 257, outlinePointStart: 0, bounds: Float32List(0));
        var previews = 0;
        Future<void> paint(double scale, {bool record = false, bool append = false, double drift = 0,
            bool preview = false, bool omitLast = false}) async {
          final frame = FrameOut(floatingEmbeds: const [],
            pinnedEmbeds: [image(1, blue, [30 * scale, 30 * scale, 6 * scale, 6 * scale])],
            tiles: [
              for (var i = 0; i < (omitLast ? 1 : 2); i++)
                VisibleTile(id: BigInt.from(i), transform: Transform(scale: scale,
                  translateX: i * (12 * scale + drift), translateY: 0),
                  changedMesh: record || (append && i == 1) ? dense : null,
                  changedStyles: record || (append && i == 1) ? [tint] : null, bounds: Float32List(4)),
            ], activeMesh: triangles([]), infinitePaper: white,
            spaceKind: SpaceKind.infinite, pages: const [], activePageIndex: 0, pageCount: 0);
          if (record) await decoded(pictures, [blue]);
          pictures.update(frame);
          final actual = await pixels((c) => pictures.paint(c, frame, pixelRatio: 1));
          final expected = await pixels((c) => pictures.paint(c, frame));
          if (preview) previews++;
          expect(pictures.debugZoomFrames, previews, reason: 'zoom frames by ${scale}x');
          final inside = (33 * scale).round();
          expect(rgb(actual, inside, inside), 0x17416c, reason: 'at ${scale}x the image is drawn live');
          expect(rgb(actual, inside, inside), rgb(expected, inside, inside));
          if (!preview) expect(rows(actual, 64), rows(expected, 64));
        }
        await paint(1, record: true, omitLast: true);
        await paint(1, omitLast: true);
        await paint(1, append: true);
        await paint(1.5, drift: 2);
        await paint(1.75, preview: true);
        await paint(1.75);
        await paint(1, preview: true);
        await paint(1);
      });
    });
  });
}
