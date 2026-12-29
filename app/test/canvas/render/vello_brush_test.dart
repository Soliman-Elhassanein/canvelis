import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart' show DirectVelloTiles;
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../../integration_test/vello_parity.dart';
import '../../support/render_frames.dart' show infinite, page, paged, selected, square, tile, white;

class _Ink {
  final _points = <double>[];
  final _counts = <int>[];
  final _vertices = <double>[];
  final _indices = <int>[];
  final runs = <StyleRun>[];

  void strokes(int color, double x, double y, {int count = 24, double step = 3, double length = 40,
      double width = 2.5, double slope = 0.35, bool highlighter = false}) {
    final start = _counts.length, pointStart = _points.length;
    for (var i = 0; i < count; i++) {
      final top = y + i * step;
      _points.addAll([x, top, x + length, top + length * slope, x + length, top + length * slope + width, x, top + width]);
      _counts.add(4);
    }
    _run(color, highlighter, start, pointStart, _points.sublist(pointStart));
  }

  void ring(int color, double cx, double cy, double r, {bool highlighter = false}) {
    final start = _counts.length, pointStart = _points.length;
    for (final (radius, sign) in [(r, 1.0), (r * 0.55, -1.0)]) {
      for (var i = 0; i < 24; i++) {
        final a = sign * i * math.pi / 12;
        _points.addAll([cx + radius * math.cos(a), cy + radius * math.sin(a)]);
      }
      _counts.add(24);
    }
    _run(color, highlighter, start, pointStart, _points.sublist(pointStart));
  }

  void fan(int color, double cx, double cy, double r, {bool highlighter = false, int count = 32}) {
    final indexStart = _indices.length;
    final first = _vertices.length ~/ 2;
    _vertices.addAll([cx, cy]);
    for (var i = 0; i <= count; i++) {
      final a = i * 2 * math.pi / count;
      _vertices.addAll([cx + r * math.cos(a), cy + r * math.sin(a) * 0.6]);
    }
    for (var i = 0; i < count; i++) {
      _indices.addAll(i.isEven ? [first, first + 1 + i, first + 2 + i] : [first + 2 + i, first + 1 + i, first]);
    }
    runs.add(StyleRun(color: color, isHighlighter: highlighter, indexStart: indexStart,
        indexCount: _indices.length - indexStart, outlineStart: _counts.length, outlineCount: 0,
        outlinePointStart: _points.length,
        bounds: highlighter ? Float32List.fromList([cx - r, cy - r, cx + r, cy + r]) : Float32List(0)));
  }

  void _run(int color, bool highlighter, int start, int pointStart, List<double> xy) {
    var (l, t, r, b) = (double.infinity, double.infinity, -double.infinity, -double.infinity);
    for (var i = 0; i < xy.length; i += 2) {
      (l, r) = (math.min(l, xy[i]), math.max(r, xy[i]));
      (t, b) = (math.min(t, xy[i + 1]), math.max(b, xy[i + 1]));
    }
    runs.add(StyleRun(color: color, isHighlighter: highlighter, indexStart: 0, indexCount: 6,
        outlineStart: start, outlineCount: _counts.length - start, outlinePointStart: pointStart,
        bounds: highlighter ? Float32List.fromList([l, t, r, b]) : Float32List(0)));
  }

  Mesh get mesh => Mesh(
        vertices: Float32List.fromList(_vertices.isEmpty ? [0, 0, 1, 0, 0, 1] : _vertices),
        indices: Uint32List.fromList(_indices.isEmpty ? [0, 1, 2] : _indices),
        outlinePoints: Float32List.fromList(_points),
        outlineCounts: Uint32List.fromList(_counts),
      );

  VisibleTile tile(int id, {double x = 0, double y = 0, double scale = 1, bool content = true}) => VisibleTile(
        id: BigInt.from(id),
        transform: Transform(scale: scale, translateX: x, translateY: y),
        changedMesh: content ? mesh : null,
        changedStyles: content ? runs : null,
        bounds: Float32List(4),
      );
}

const _blue = 0xff1565c0, _red = 0xffc62828, _green = 0x8000a040, _orange = 0xffef6c00;
const _yellow = 0xfff5c518, _pink = 0xffec407a, _dark = 0xff202020;

_Ink _pens() => _Ink()
  ..strokes(_blue, 4, 4)
  ..strokes(_red, 20, 10, count: 20)
  ..strokes(_green, 10, 30, count: 20, slope: -0.2)
  ..ring(_dark, 70, 40, 18)
  ..fan(_orange, 30, 90, 20);

_Ink _highlighted() => _Ink()
  ..strokes(_dark, 4, 4, count: 40, step: 2.5, width: 1.5)
  ..strokes(_yellow, 0, 20, count: 4, step: 9, width: 8, slope: 0.05, highlighter: true)
  ..strokes(_pink, 30, 0, count: 1, length: 30, width: 70, slope: 0.6, highlighter: true)
  ..fan(_yellow, 60, 80, 22, highlighter: true)
  ..strokes(_blue, 40, 60, count: 30, width: 1.5);

const _darkPaper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xff1e1e24,
    basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
    lineColor: 0xff424959, imageCoverFit: true);

Future<void> _until(bool Function() done, {Duration timeout = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  final requireGpu = Platform.environment.containsKey('CANVELIS_REQUIRE_GPU');

  test('ink becomes layers that keep run order and preserve blend modes', () {
    final ink = _highlighted();
    final blend = VelloInk.of(ink.mesh, ink.runs)!;
    expect([for (final l in blend.layers) l.blend], [
      ui.BlendMode.srcOver, ui.BlendMode.darken, ui.BlendMode.darken, ui.BlendMode.darken, ui.BlendMode.srcOver,
    ]);
    expect(blend.colors[1], highlighterInk(_yellow).toARGB32());
    final multiply = VelloInk.of(ink.mesh, ink.runs, overlap: HighlighterOverlap.darken)!;
    expect(multiply.layers[1].blend, ui.BlendMode.multiply);
    final dark = VelloInk.of(ink.mesh, ink.runs, darkPaper: true)!;
    expect(dark.layers, hasLength(1), reason: 'on dark paper a highlighter is translucent ink in one layer');
    expect(dark.colors[1] >>> 24, 96);
    final pens = VelloInk.of(_pens().mesh, _pens().runs)!;
    expect(pens.layers, hasLength(1));
    expect(pens.colors, [_blue, _red, _green, _dark, _orange]);
    expect(pens.counts.last, 3, reason: 'triangles become contours');
    final translucentTriangles = _Ink()..fan(0x80ef6c00, 0, 0, 10);
    expect(VelloInk.of(translucentTriangles.mesh, translucentTriangles.runs), isNull,
        reason: 'the presenter blends overlapping translucent triangles twice; Vello would not');
    expect(VelloInk.of(Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0)), null), isNull, reason: 'no ink, nothing to rasterize');
  });

  test('triangles of either winding fill as their union', () {
    final ink = _Ink()..fan(_orange, 0, 0, 10, count: 4);
    final vello = VelloInk.of(ink.mesh, ink.runs)!;
    for (var c = 0; c < vello.counts.length; c++) {
      final p = vello.points.sublist(c * 6, c * 6 + 6);
      final area = (p[2] - p[0]) * (p[5] - p[1]) - (p[3] - p[1]) * (p[4] - p[0]);
      expect(area, greaterThan(0));
    }
  });

  test('contiguous outline meshes reuse backing buffers and skip degenerate contours', () {
    final contiguous = _Ink()..strokes(_blue, 10, 20, count: 3, length: 40, width: 4);
    final mesh = contiguous.mesh;
    final zeroCopy = VelloInk.of(mesh, contiguous.runs)!;
    expect(identical(zeroCopy.points, mesh.outlinePoints), isTrue);
    expect(identical(zeroCopy.counts, mesh.outlineCounts), isTrue);

    final withDegenerate = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([0, 0, 10, 0, 10, 10, 50, 50, 60, 50, 100, 100, 110, 100, 110, 110]),
      outlineCounts: Uint32List.fromList([3, 2, 3]),
    );
    final filtered = VelloInk.of(withDegenerate, [
      StyleRun(
        color: _blue,
        isHighlighter: false,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 3,
        outlinePointStart: 0,
        bounds: Float32List(0),
      ),
    ])!;
    expect(filtered.counts, [3, 3]);
    expect(filtered.points, [0, 0, 10, 0, 10, 10, 100, 100, 110, 100, 110, 110]);
  });

  for (final fallback in [false, true]) {
    for (final pages in [false, true]) {
      final path = fallback ? 'direct fallback' : 'CPU';
      final sheet = pages ? 'page' : 'infinite paper';
      test('$path and export keep first and settled ink colors on $sheet', () async {
        final cache = VelloTiles(Frames(), preferGpu: false);
        final presenter = FlutterPresenter(vello: fallback ? DirectVelloTiles(Frames(), fallback: cache) : cache)
          ..viewport = const ui.Size(96, 64);
        addTearDown(presenter.dispose);
        FrameOut scene(bool moved) {
          final tiles = [tile(1, mesh: square(0, 0, 8, 8), x: moved ? 8 : 32, y: 8, scale: 2)];
          final live = moved ? square(32, 8, 48, 24) : square(8, 8, 24, 24);
          final selection = selected(
            mesh: square(0, 0, 12, 6),
            bounds: [32, 32, 44, 38],
            pivot: [32, 32],
            dx: moved ? 44 : 0,
            angle: math.pi / 2,
            scale: 2,
          );
          return pages
              ? paged([page(1, [0, 0, 96, 64], tiles, live: live, paper: _darkPaper)], selection: selection)
              : infinite(tiles, live: live, selection: selection, paper: _darkPaper);
        }

        final prior = scene(false);
        presenter.update(prior);
        await shot(presenter, prior, 1, vello: true);
        await _until(() => cache.debugPending == 0 && cache.ready > 0 && !cache.moving);
        await presenter.screenUpload.whenIdle;
        final previous = ByteData.sublistView(await shot(presenter, prior, 1, vello: true));
        expect(previous.getUint32((50 * 96 + 30) * 4), 0xad1457ff);
        expect(previous.getUint32((50 * 96 + 74) * 4), 0x1e1e24ff);
        expect(previous.getUint32((16 * 96 + 20) * 4), 0x00897bff);
        expect(previous.getUint32((16 * 96 + 40) * 4), 0xc62828ff);
        final frame = scene(true);

        Future<void> check(String step, {required bool screen}) async {
          final ratio = screen ? 1.0 : 2.0;
          final pixels = ByteData.sublistView(await shot(presenter, frame, ratio, vello: screen));
          for (final (x, y, rgba) in [
            (20, 20, 0xc62828ff),
            (40, 16, 0x00897bff),
            (70, 50, 0xad1457ff),
            (30, 50, 0x1e1e24ff),
            (74, 50, 0xad1457ff),
            (78, 50, 0x1e1e24ff),
            (38, 35, 0x1e1e24ff),
            (84, 38, 0x1e1e24ff),
          ]) {
            final offset = ((y * ratio).round() * (96 * ratio).round() + (x * ratio).round()) * 4;
            expect(pixels.getUint32(offset), rgba, reason: '$step at ($x, $y)');
          }
        }

        presenter.update(frame);
        await check('first screen', screen: true);
        await check('first export', screen: false);
        presenter.update(frame);
        await _until(() => cache.debugPending == 0 && cache.ready > 0 && !cache.moving);
        await presenter.screenUpload.whenIdle;
        final before = cache.debugDraws;
        await check('settled screen', screen: true);
        if (pages) {
          expect(presenter.lastCompositionPath, CompositionPresentationPath.velloComposed);
        } else {
          expect(cache.debugDraws, greaterThan(before));
        }
        await check('settled export', screen: false);
      });
    }
  }

  for (final gpu in [false, true]) {
    final backend = gpu ? 'GPU' : 'CPU';

    Future<(FlutterPresenter, VelloTiles)> open(ui.Size size, {HighlighterOverlap overlap = HighlighterOverlap.blend}) async {
      final cache = VelloTiles(Frames(), preferGpu: gpu);
      final presenter = FlutterPresenter(vello: cache)
        ..viewport = size
        ..overlap = overlap;
      addTearDown(presenter.dispose);
      return (presenter, cache);
    }

    Future<void> ready(VelloTiles cache, int tiles) async {
      await _until(() => cache.debugPending == 0 && cache.ready == tiles && !cache.moving);
      if (cache.preferGpu && requireGpu) expect(cache.gpuTiles, greaterThan(0), reason: 'rasters come from the GPU');
      if (!cache.preferGpu) expect(cache.gpuTiles, 0);
    }

    for (final ratio in [1.0, 2.0]) {
      test('$backend at ${ratio}x: mixed, translucent and triangle pen ink match Vello CPU', () async {
        final (presenter, cache) = await open(const ui.Size(120, 120));
        presenter.pixelRatio = ratio;
        final ink = _pens();
        presenter.update(infinite([ink.tile(1, x: 3, y: 5)]));
        await ready(cache, 1);
        expectVelloMatch(await comparePaint(presenter, infinite([ink.tile(1, x: 3, y: 5, content: false)]), ratio), 1, 'pens');
      });

      for (final overlap in HighlighterOverlap.values) {
        for (final paper in [white, _darkPaper]) {
          final dark = paper == _darkPaper;
          test('$backend at ${ratio}x: highlighters ${overlap.name} on ${dark ? 'dark' : 'light'} paper match Vello CPU',
              () async {
            final (presenter, cache) = await open(const ui.Size(120, 120), overlap: overlap);
            presenter.pixelRatio = ratio;
            final ink = _highlighted();
            presenter.update(infinite([ink.tile(1, x: 6, y: 4)], paper: paper));
            await ready(cache, 1);
            final layers = VelloInk.of(ink.mesh, ink.runs, overlap: overlap, darkPaper: dark)!.layers.length;
            expectVelloMatch(
                await comparePaint(presenter, infinite([ink.tile(1, x: 6, y: 4, content: false)], paper: paper), ratio),
                layers, 'highlighters');
          });
        }
      }
    }

    for (final paper in [white, _darkPaper]) {
      final dark = paper == _darkPaper;
      test('$backend: crossing highlighters retain pen order during a pan on ${dark ? 'dark' : 'light'} paper', () async {
        final (presenter, cache) = await open(const ui.Size(128, 128));
        presenter.pixelRatio = 1;
        final ink = _Ink()
          ..strokes(_blue, 4, 4, length: 88, step: 4, width: 2, slope: 0)
          ..strokes(_yellow, 0, 4, count: 6, length: 80, step: 12, width: 8, slope: 0.25, highlighter: true)
          ..strokes(_pink, 16, 28, count: 6, length: 84, step: 12, width: 8, slope: -0.25, highlighter: true)
          ..strokes(_red, 4, 6, length: 88, step: 4, width: 1, slope: 0);
        FrameOut frame(double x, {bool content = false}) =>
            infinite([ink.tile(1, x: x, scale: 1.25, content: content)], paper: paper);
        presenter.update(frame(0, content: true));
        await ready(cache, 1);
        final layers = dark ? 1 : 4;
        for (final (step, x) in [('still', 0.0), ('pan', -48.0), ('edge', -123.0), ('empty', -140.0), ('return', 0.0)]) {
          final view = frame(x);
          presenter.update(view);
          expectVelloMatch(await comparePaint(presenter, view, 1), step == 'empty' ? 0 : layers, step);
        }
      });
    }

    for (final (scale, x, y) in [(1.0, 0.0, 9.9375), (12.0, -450.25, 9.25)]) {
      test('$backend: fractional tile origin at ${scale}x preserves an aligned stroke edge across pans', () async {
        final (presenter, cache) = await open(const ui.Size(160, 120));
        final ink = _Ink()..strokes(_blue, 0, 0.0625, count: 1, length: 120, width: 2, slope: 0);
        FrameOut at(double dy, {bool content = false}) =>
            infinite([ink.tile(1, x: x, y: y + dy, scale: scale, content: content)]);
        presenter.update(at(0, content: true));
        await ready(cache, 1);
        final jobs = cache.debugJobs;
        for (final dy in [0.0, 0.25, 0.5, 0.75, 1.0]) {
          final frame = at(dy);
          presenter.update(frame);
          expect(cache.canPaint(frame.tiles.single, 1), isTrue);
          if (dy != dy.roundToDouble()) continue;
          final before = cache.debugDraws;
          final rgba = ByteData.sublistView(await shot(presenter, frame, 1, vello: true));
          expect(cache.debugDraws - before, greaterThanOrEqualTo(scale == 1 ? 1 : 2));
          for (final column in [60, 61, 62, 63]) {
            final offset = ((10 + dy.toInt()) * 160 + column) * 4;
            expect(rgba.getUint32(offset - 160 * 4), 0xffffffff, reason: 'paper at x=$column dy=$dy');
            expect(rgba.getUint32(offset), 0x1565c0ff, reason: 'ink at x=$column dy=$dy');
          }
        }
        await ready(cache, 1);
        expect(cache.debugJobs, jobs, reason: 'fractional panning reuses the raster grid');
      });
    }

    test('$backend: a fractionally moved copy matches a cold raster without rerasterizing its source', () async {
      const size = ui.Size(160, 120);
      final ink = _Ink()..strokes(_blue, 0, 0, count: 6, length: 100, width: 3, slope: 0);
      FrameOut at(double y, {bool content = false, int view = 1, double pan = 0}) => infinite([
        ink.tile(1, x: 5, y: 4.25 + pan, scale: 0.45158, content: content),
        ink.tile(2, x: 65, y: y + pan, scale: 0.45158, content: content),
      ], view: view);

      final (presenter, cache) = await open(size);
      presenter.update(at(10.25, content: true));
      await ready(cache, 2);
      final jobs = cache.debugJobs;
      presenter.update(at(11.25));
      await ready(cache, 2);
      expect(cache.debugJobs, jobs, reason: 'whole pixel move');
      presenter.update(infinite([at(11.25).tiles.first], view: 1));
      final moved = at(69.5, content: true);
      presenter.update(moved);
      await ready(cache, 2);
      final shown = await shot(presenter, moved, 1, vello: true);
      final (cold, fresh) = await open(size);
      cold.update(moved);
      await ready(fresh, 2);
      expect(shown, await shot(cold, moved, 1, vello: true));
      expect(cache.debugJobs, jobs + 1, reason: 'only the copy changed pixel phase');

      final panned = at(69.5, view: 2, pan: 0.25);
      presenter.update(panned);
      presenter.update(panned);
      await ready(cache, 2);
      expect(cache.debugJobs, jobs + 1, reason: 'camera pan and redraw reuse both rasters');

      presenter.update(at(70.25, view: 2, pan: 0.25));
      await ready(cache, 2);
      expect(cache.debugJobs, jobs + 1, reason: 'the copy returned to its cached pixel phase');
      presenter.update(at(70, view: 2, pan: 0.25));
      presenter.update(at(70.125, view: 2, pan: 0.25));
      await ready(cache, 2);
      expect(cache.debugStale, 1, reason: 'the first pending placement cannot replace the second');
    });

    test('$backend: a settled 12x zoom matches a cold 12x raster across a cell boundary', () async {
      final ink = _Ink();
      for (var i = 0; i < 64; i++) {
        ink.strokes(i.isEven ? _blue : _red, 0, i * 0.375, count: 1, length: 120, width: 2, slope: 0);
      }

      Future<Uint8List> render({required bool zoom}) async {
        final (presenter, cache) = await open(const ui.Size(160, 120));
        if (zoom) {
          presenter.update(infinite([ink.tile(1)]));
          await ready(cache, 1);
        }
        final tile = ink.tile(1, x: -450.25, y: -72.375, scale: 12, content: !zoom);
        final frame = infinite([tile]);
        presenter.update(frame);
        expect(cache.moving, zoom);
        await ready(cache, 1);
        expect(cache.canPaint(tile, 1), isTrue);
        final before = cache.debugDraws;
        final pixels = await shot(presenter, frame, 1, vello: true);
        expect(cache.debugDraws - before, greaterThanOrEqualTo(2));
        return pixels;
      }

      final cold = await render(zoom: false);
      final settled = await render(zoom: true);
      expect(settled, cold, reason: 'the power-of-two preview must not affect settled pixels');
    });

    for (final (x, y) in [(-900.0, -700.0), (-900.3, -700.45)]) {
      test('$backend: exact deep zoom at ($x, $y) draws clipped cells that meet without seams', () async {
        final (presenter, cache) = await open(const ui.Size(160, 120));
        presenter.pixelRatio = 2;
        final ink = _highlighted();
        presenter.update(infinite([ink.tile(1, x: x, y: y, scale: 24)]));
        await ready(cache, 1);
        final result = await comparePaint(presenter, infinite([ink.tile(1, x: x, y: y, scale: 24, content: false)]), 2);
        expect(result.draws, greaterThan(5), reason: 'several layers in several cells');
        expectVelloMatch(result, result.draws, 'deep zoom');
      });
    }

    test('$backend: page ink, inside the sheet and in its overflow, matches Vello CPU', () async {
      final (presenter, cache) = await open(const ui.Size(160, 140));
      presenter.pixelRatio = 1;
      final ink = _highlighted();
      FrameOut frame(bool content) {
        final sheet = page(1, [10, 10, 80, 90], [ink.tile(1, x: 20, y: 20, content: content)]);
        return paged([
          PageFrameOut(pinnedEmbeds: const [], pageId: sheet.pageId, pageNumber: 1, rectScreen: sheet.rectScreen,
              paper: sheet.paper, tiles: sheet.tiles, activeMesh: sheet.activeMesh, hasOverflow: true),
        ]);
      }

      presenter.update(frame(true));
      await ready(cache, 1);
      final layers = VelloInk.of(ink.mesh, ink.runs)!.layers.length;
      expectVelloMatch(await comparePaint(presenter, frame(false), 1), 2 * layers, 'page sheet and overflow');
      final draws = cache.debugDraws;
      await shot(presenter, frame(false), 1, vello: false);
      expect(cache.debugDraws, draws, reason: 'page export is independent of screen rasters');
    });

    test('$backend: overlap and paper changes restyle rasters exactly when pictures restyle', () async {
      final (presenter, cache) = await open(const ui.Size(120, 120));
      presenter.pixelRatio = 1;
      final ink = _highlighted();
      FrameOut frame(PaperSpecOut paper, {bool content = false}) =>
          infinite([ink.tile(1, x: 6, y: 4, content: content)], paper: paper);
      Future<void> matches(PaperSpecOut paper, HighlighterOverlap overlap, bool darkInk, String step) async {
        await ready(cache, 1);
        final layers = VelloInk.of(ink.mesh, ink.runs, overlap: overlap, darkPaper: darkInk)!.layers.length;
        expectVelloMatch(await comparePaint(presenter, frame(paper), 1), layers, step);
      }

      presenter.update(frame(white, content: true));
      await matches(white, HighlighterOverlap.blend, false, 'blend');
      final jobs = cache.debugJobs;
      presenter.overlap = HighlighterOverlap.darken;
      presenter.update(frame(white));
      expect(cache.ready, 0, reason: 'the old style cannot be reused after overlap changes');
      await matches(white, HighlighterOverlap.darken, false, 'overlap changed with retained geometry');
      expect(cache.debugJobs, greaterThan(jobs));
      final darkened = cache.debugJobs;
      presenter.update(frame(white, content: true));
      await matches(white, HighlighterOverlap.darken, false, 'resent in darken');
      expect(cache.debugJobs, darkened);
      presenter.update(frame(_darkPaper));
      expect(cache.ready, 0, reason: 'a paper change invalidates the old highlighter style');
      await matches(_darkPaper, HighlighterOverlap.darken, true, 'paper changed with retained geometry');
      expect(cache.debugJobs, greaterThan(darkened));
      presenter.update(frame(_darkPaper, content: true));
      await matches(_darkPaper, HighlighterOverlap.darken, true, 'resent on dark paper');
    });

    test('$backend: erasing ink never shows the old raster and the new one matches', () async {
      final (presenter, cache) = await open(const ui.Size(120, 120));
      final before = _pens();
      presenter.update(infinite([before.tile(1)]));
      await ready(cache, 1);
      final after = _Ink()
        ..strokes(_blue, 4, 4, count: 44, step: 1.5)
        ..strokes(_green, 10, 30, count: 20, slope: -0.2)
        ..ring(_dark, 70, 40, 18);
      final erased = infinite([after.tile(1)]);
      presenter.update(erased);
      expect(cache.ready, 0, reason: 'the erased raster is gone at once');
      final still = infinite([after.tile(1, content: false)]);
      final draws = cache.debugDraws;
      final vector = await shot(presenter, still, 1, vello: false);
      expect(await shot(presenter, still, 1, vello: true), vector, reason: 'synchronous Vello until the new raster lands');
      expect(cache.debugDraws, draws);
      await ready(cache, 1);
      expectVelloMatch(await comparePaint(presenter, still, 1), 1, 'erased');
      final sparse = _Ink()..ring(_dark, 70, 40, 18);
      presenter.update(infinite([sparse.tile(1)]));
      await ready(cache, 1);
      expectVelloMatch(await comparePaint(presenter, infinite([sparse.tile(1, content: false)]), 1), 1,
          'a single stroke left after erasing');
    });

    test('$backend: live ink and its prediction use synchronous Vello while moving and match the settled raster', () async {
      final (presenter, cache) = await open(const ui.Size(120, 120));
      final committed = _highlighted();
      final layers = VelloInk.of(committed.mesh, committed.runs)!.layers.length;
      Mesh stroke(double reach) => (_Ink()..strokes(_red, 10, 50, count: 1, length: reach, width: 4)).mesh;
      FrameOut frame(Mesh live, {bool content = false}) {
        final run = (_Ink()..strokes(_red, 10, 50, count: 1, length: 10, width: 4)).runs.single;
        return FrameOut(
          floatingEmbeds: const [], pinnedEmbeds: const [],
          tiles: [committed.tile(1, content: content)],
          activeMesh: live, activeStyle: run,
          activeTransform: const Transform(scale: 1, translateX: 0, translateY: 0),
          infinitePaper: white, spaceKind: SpaceKind.infinite, pages: const [], activePageIndex: 0, pageCount: 0,
        );
      }

      presenter.update(frame(stroke(20), content: true));
      await ready(cache, 1);
      for (var reach = 24.0; reach < 60; reach += 6) {
        final moving = frame(stroke(reach));
        presenter.update(moving);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final result = await comparePaint(presenter, moving, 1);
        expect(result.draws, layers, reason: 'committed ink stays cached and the moving stroke uses synchronous Vello');
        expect((result.inside, result.edges < 0.06), (0, true));
      }
      final predicted = frame(stroke(66));
      presenter.update(predicted);
      presenter.update(predicted);
      await _until(() => cache.debugPending == 0);
      expectVelloMatch(await comparePaint(presenter, predicted, 1), layers + 1, 'held live stroke');
      final lifted = frame(stroke(60));
      presenter.update(lifted);
      final result = await comparePaint(presenter, lifted, 1);
      expect(result.draws, layers, reason: 'the predicted raster is never shown for the corrected stroke');
      expect((result.inside, result.edges < 0.06), (0, true));
    });
  }
}
