import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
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

FrameOut tileFrame(
  Mesh? mesh, {
  double scale = 1,
  double x = 0,
  List<StyleRun>? styles,
}) => FrameOut(
  floatingEmbeds: const [],
  pinnedEmbeds: const [],
  tiles: [VisibleTile(id: BigInt.one,
    transform: Transform(scale: scale, translateX: x, translateY: 0),
      changedMesh: mesh,
      changedStyles: styles,
      bounds: Float32List(4),
    ),
  ],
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

void paper(ui.Canvas canvas) {
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xffffffff));
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 20, 64, 8),
    ui.Paint()..color = const ui.Color(0xff202020),
  );
}

void paintVelloInk(
  ui.Canvas canvas,
  Mesh mesh, {
  List<StyleRun>? styles,
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  bool darkPaper = false,
  ui.Size viewport = const ui.Size(64, 64),
}) {
  final ink = VelloInk.of(
    mesh,
    styles,
    overlap: overlap,
    darkPaper: darkPaper,
    frame: true,
  );
  if (ink == null) return;
  final raster = ScreenInk(viewport, 1, maxPixels: 1 << 20, maxRuns: 1 << 20);
  raster.add(canvas, ink, (a: 1, b: 0, c: 0, d: 1, x: 0, y: 0));
  raster.flush(canvas);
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
    final data = await pixels((canvas) => paintVelloInk(canvas, mesh));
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
    var data = await pixels(
        (canvas) => paintVelloInk(
          canvas,
          mesh,
      styles: [run(0xFFD93025, 0, 3), run(0xFF1E64E8, 3, 3)]));
    expect(rgb(data, 2, 2), 0xD93025);
    expect(rgb(data, 36, 36), 0x1E64E8);
      data = await pixels(
        (canvas) => paintVelloInk(canvas, mesh, styles: const []),
      );
    expect(rgb(data, 2, 2), 0x202020);
    expect(rgb(data, 36, 36), 0x202020);
  });

  for (final overlap in HighlighterOverlap.values) {
    test('one highlighter stroke tints evenly where it overlaps itself and keeps ink dark (${overlap.name})',
        () async {
      final overlapping = triangles([0, 0, 64, 0, 0, 64, 0, 0, 64, 0, 64, 64]);
      final data = await pixels((canvas) {
        paper(canvas);
          paintVelloInk(
            canvas,
            overlapping,
            styles: [run(0xFFF5C518, 0, 6, highlighter: true)],
            overlap: overlap,
          );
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
        paintVelloInk(
          canvas,
          mesh,
          overlap: overlap,
            styles: [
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
        windowCorners: false,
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
          windowCorners: false,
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
        windowCorners: false,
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

  FrameOut selecting({
    List<double> bounds = const [],
    List<double> outline = const [],
    List<double> pivot = const [],
    double scale = 1,
    double angle = 0,
    bool page = false,
  }) => FrameOut(
    floatingEmbeds: const [],
    pinnedEmbeds: const [],
    tiles: const [],
    activeMesh: triangles([]),
    selection: SelectionOut(
      outline: Float32List.fromList(outline),
      bounds: Float32List.fromList(bounds),
      pivot: Float32List.fromList(pivot),
      windowCorners: false,
      scale: scale,
      angle: angle,
      moved: Float32List(2),
      hasEmbed: false,
      hasInk: false,
    ),
    spaceKind: page ? SpaceKind.pages : SpaceKind.infinite,
    pages: [
      if (page)
        PageFrameOut(
          pinnedEmbeds: const [],
          pageId: BigInt.one,
          pageNumber: 1,
          rectScreen: Float32List.fromList([0, 0, 64, 64]),
          paper: const PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xFFFFFFFF,
            basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
            lineColor: 0xFFD6DCE6, imageCoverFit: true),
          tiles: [VisibleTile(id: BigInt.one, transform: const Transform(scale: 1, translateX: 0, translateY: 0),
            bounds: Float32List(4))],
          activeMesh: triangles([]),
          hasOverflow: false,
        ),
    ],
    activePageIndex: 0,
    pageCount: page ? 1 : 0,
  );

  test('a selection box or lasso of any size is drawn at once', () async {
    final pictures = TilePictures()..viewport = const ui.Size(64, 64);
    addTearDown(pictures.dispose);
    for (final far in [2e7, 1e17, 3e38, double.infinity, double.nan]) {
      final box = [10.0, 10.0, far, far];
      final around = [-far, -far, far, far];
      for (final (name, frame) in [
        ('box', selecting(bounds: box)),
        ('box around the window', selecting(bounds: around)),
        ('box off the window', selecting(bounds: [far / 2, far / 2, far, far])),
        ('turned and shrunk box', selecting(bounds: box, pivot: [10, 10], scale: 1e-7, angle: 0.4)),
        ('grown box', selecting(bounds: box, pivot: [10, 10], scale: 1e6)),
        ('lasso', selecting(outline: [10, 10, far, 10, far, far, 10, far])),
        ('box on a page', selecting(bounds: box, page: true)),
        ('lasso on a page', selecting(outline: [10, 10, far, 10, far, far, 10, far], page: true)),
      ]) {
        pictures.update(frame);
        final recorder = ui.PictureRecorder();
        final watch = Stopwatch()..start();
        pictures.paint(ui.Canvas(recorder), frame);
        recorder.endRecording().dispose();
        expect(watch.elapsedMilliseconds, lessThan(500), reason: '$name reaching to $far');
      }
    }
    final edge = selecting(bounds: [-1e30, 10, 1e30, 1e30]);
    pictures.update(edge);
    final data = await pixels((canvas) => pictures.paint(canvas, edge));
    expect([for (var x = 0; x < 64; x++) if (alpha(data, x, 10) > 128) x].length, inInclusiveRange(30, 40),
      reason: 'the edge in the window is still dashed');
  });

  test('dashes in the window stay in place however far the box or lasso reaches', () async {
    final pictures = TilePictures()..viewport = const ui.Size(64, 64);
    addTearDown(pictures.dispose);
    Future<Uint8List> shown(FrameOut frame, {double panned = 0}) async {
      pictures.update(frame);
      return (await pixels((canvas) => pictures.paint(canvas..translate(-panned, -panned), frame))).buffer.asUint8List();
    }

    int marks(Uint8List data) => [for (var i = 3; i < data.length; i += 4) if (data[i] > 128) 1].length;
    int farthest(Uint8List a, Uint8List b) => [for (var i = 0; i < a.length; i++) (a[i] - b[i]).abs()].reduce(math.max);
    List<double> corners(double l, double t, double r, double b) => [l, t, r, t, r, b, l, b];
    for (final (name, near, far) in [
      ('top left', [10.0, 10.0, 1310.0, 1310.0], [10.0, 10.0, 130010.0, 130010.0]),
      ('bottom right', [-1253.0, -1253.0, 47.0, 47.0], [-129953.0, -129953.0, 47.0, 47.0]),
      ('sides', [30.0, -1270.0, 1330.0, 1330.0], [30.0, -129970.0, 130030.0, 130030.0]),
    ]) {
      for (final (angle, scale) in [(0.0, 1.0), (0.4, 1.0), (-0.3, 0.7)]) {
        final expected = await shown(selecting(bounds: near, pivot: [32, 32], angle: angle, scale: scale));
        expect(marks(expected), greaterThan(20), reason: name);
        final reaching = await shown(selecting(bounds: far, pivot: [32, 32], angle: angle, scale: scale));
        expect(farthest(expected, reaching), lessThan(8), reason: '$name box at $angle and $scale');
      }
      final [l, t, r, b] = near;
      final [fl, ft, fr, fb] = far;
      final expected = await shown(selecting(outline: corners(l, t, r, b)));
      expect(marks(expected), greaterThan(20), reason: '$name lasso');
      expect(farthest(expected, await shown(selecting(outline: corners(fl, ft, fr, fb)))), lessThan(8),
        reason: '$name lasso');
      final moved = [for (final side in far) side + 5];
      expect(farthest(await shown(selecting(bounds: far)), await shown(selecting(bounds: moved), panned: 5)), lessThan(8),
        reason: '$name box after panning');
    }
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
    final rawMesh = triangles([16, 16, 112, 106, 110, 109]);
    final dataRaw = await raster(128, 128, (canvas) {
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 128, 128), ui.Paint()..color = const ui.Color(0xffffffff));
      paintVelloInk(canvas, rawMesh, viewport: const ui.Size(128, 128));
    });
    var rawAaPixels = 0;
    for (var y = 0; y < 128; y++) {
      for (var x = 0; x < 128; x++) {
        final r = (pixelRgb(dataRaw, 128, x, y) >> 16) & 0xff;
        if (r > 0x20 && r < 0xFF) rawAaPixels++;
      }
    }
    expect(
      rawAaPixels,
      greaterThan(0),
        reason:
            'Vello triangle ink retains edge coverage after CPU screen rasterization',
      );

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

  test(
    'Vello highlighter stays above committed ink in overlap order',
    () async {
    final mesh = triangles([
        12,
        12,
        52,
        12,
        12,
        52,
        52,
        12,
        52,
        52,
        12,
        52,
        24,
        24,
        56,
        24,
        24,
        56,
        56,
        24,
        56,
        56,
        24,
        56,
      ]);
      final frame = tileFrame(
        mesh,
        styles: [
          run(0xffaaaaaa, 0, 6),
          run(0xfff5c518, 6, 6, highlighter: true),
        ],
      );
    final presenter = TilePictures()..viewport = const ui.Size(64, 64);
    addTearDown(presenter.dispose);
    presenter.update(frame);
      final data = await pixels(
        (canvas) => presenter.paintScreen(
          canvas,
          frame,
          pixelRatio: 1,
          deviceAligned: false,
        ),
      );
    expect(rgb(data, 16, 16), 0xaaaaaa);
    final overlap = rgb(data, 30, 30);
    expect(overlap, isNot(0xaaaaaa));
    expect((overlap >> 16) & 0xff, lessThanOrEqualTo(0xaa));
    expect((overlap >> 8) & 0xff, lessThanOrEqualTo(0xaa));
    expect(overlap & 0xff, lessThanOrEqualTo(0xaa));
      expect(
        rgb(data, 54, 25),
        highlighterInk(0xfff5c518).toARGB32() & 0xffffff,
      );
    expect(alpha(data, 60, 60), 0);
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
      final pictures = TilePictures()
        ..viewport = const ui.Size(128, 128)
        ..overlap = overlap
        ..update(f);
      addTearDown(pictures.dispose);
      final data = await raster(128, 128, (canvas) => pictures.paint(canvas, f));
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

  group('Vello screen ink', () {
    const white = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xFFFFFFFF,
      basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
      lineColor: 0xFFD6DCE6, imageCoverFit: true);

    FrameOut scene(List<VisibleTile> tiles) => FrameOut(
      floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: tiles,
      activeMesh: triangles([]),
      infinitePaper: white,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

    test(
      'cold CPU raster keeps changed and retained tile placement and removes stale ink',
      () async {
      final presenter = TilePictures()..viewport = const ui.Size(64, 64);
      addTearDown(presenter.dispose);
      final first = scene([
        VisibleTile(
          id: BigInt.one,
          transform: const Transform(scale: 1, translateX: 0, translateY: 0),
          changedMesh: triangles([4, 4, 20, 4, 4, 20]),
          bounds: Float32List(4),
          ),
        ]);
      presenter.update(first);
        var data = await pixels(
          (canvas) => presenter.paintScreen(
            canvas,
            first,
            pixelRatio: 1,
            deviceAligned: false,
          ),
        );
      expect(rgb(data, 8, 8), 0x202020);
      expect(rgb(data, 30, 30), 0xFFFFFF);

      final moved = scene([
        VisibleTile(
          id: BigInt.one,
          transform: const Transform(scale: 1, translateX: 10, translateY: 0),
          bounds: Float32List(4),
          ),
        ]);
      presenter.update(moved);
        data = await pixels(
          (canvas) => presenter.paintScreen(
            canvas,
            moved,
            pixelRatio: 1,
            deviceAligned: false,
          ),
        );
      expect(rgb(data, 8, 8), 0xFFFFFF);
      expect(rgb(data, 18, 8), 0x202020);

      final removed = scene(const []);
      presenter.update(removed);
        data = await pixels(
          (canvas) => presenter.paintScreen(
            canvas,
            removed,
            pixelRatio: 1,
            deviceAligned: false,
          ),
        );
      expect(rgb(data, 18, 8), 0xFFFFFF);
      },
    );

    test(
      'screen output clips to its viewport while retaining Vello ink pixels',
      () async {
      final presenter = TilePictures()..viewport = const ui.Size(32, 32);
      addTearDown(presenter.dispose);
      final frame = scene([
        VisibleTile(
          id: BigInt.one,
          transform: const Transform(scale: 1, translateX: 0, translateY: 0),
          changedMesh: triangles([24, 4, 60, 4, 24, 32]),
          bounds: Float32List(4),
          ),
        ]);
      presenter.update(frame);
        final data = await pixels(
          (canvas) => presenter.paintScreen(
            canvas,
            frame,
            pixelRatio: 1,
            deviceAligned: false,
          ),
        );
      expect(rgb(data, 28, 8), 0x202020);
      expect(alpha(data, 48, 8), 0);
      });
    });
}
