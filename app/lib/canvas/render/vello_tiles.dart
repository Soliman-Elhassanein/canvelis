import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show Matrix4;

import '../../settings.dart' show DrawingPresets, HighlighterOverlap;
import '../../src/rust/api.dart' show InkMark, Stretch, VelloTint, rasterizeInkFills;
import '../../src/rust/scene.dart' show StyleRun, Transform, VisibleTile;
import '../../src/rust/stroke.dart' show Mesh;
import 'frame_owner.dart';
import 'highlighter.dart';
import 'picture_memory.dart';
import 'vello_scheduler.dart';

Transform? activeInkTransform(Mesh mesh, Transform? at) =>
    at != null && (mesh.indices.isNotEmpty || mesh.outlineCounts.isNotEmpty) ? at : null;

typedef Glow = (Transform, List<(ui.Path, ui.Paint)>);
typedef PageGlow = (ui.Rect? page, List<Glow> glow);

enum VelloPresentationPath {
  gpuDirect,
  gpuReadback,
  cpuReadback,
  mixed,
  unavailable,
}

class VelloRequest {
  const VelloRequest(this.points, this.counts, this.color, this.scale, {this.colors, this.fillCounts});

  final Float32List points;
  final Uint32List counts;
  final int color;
  final double scale;
  final Uint32List? colors;
  final Uint32List? fillCounts;
}

abstract interface class VelloSurface {
  int get width;
  int get height;
  bool get gpu;

  void draw(ui.Canvas canvas, ui.Rect source, ui.Rect destination, {ui.BlendMode blend = ui.BlendMode.srcOver});

  void dispose();
}

class VelloResult {
  const VelloResult(this.surface, this.left, this.top);

  final VelloSurface surface;
  final double left;
  final double top;
}

abstract interface class VelloRasterizer {
  Future<VelloResult?> raster(VelloRequest request);
}

class ImageSurface implements VelloSurface {
  ImageSurface(this.image, {required this.gpu});

  final ui.Image image;
  @override
  final bool gpu;
  static final _paints = <ui.BlendMode, ui.Paint>{};

  @override
  int get width => image.width;
  @override
  int get height => image.height;

  @override
  void draw(ui.Canvas canvas, ui.Rect source, ui.Rect destination, {ui.BlendMode blend = ui.BlendMode.srcOver}) =>
      canvas.drawImageRect(image, source, destination, _paints.putIfAbsent(blend, () => ui.Paint()
        ..filterQuality = ui.FilterQuality.low
        ..blendMode = blend));

  @override
  void dispose() => image.dispose();
}

class BridgeRasterizer implements VelloRasterizer {
  const BridgeRasterizer({this.preferGpu = true});

  final bool preferGpu;

  @override
  Future<VelloResult?> raster(VelloRequest request) async {
    final result = await rasterizeInkFills(
      points: request.points,
      counts: request.counts,
      colors: request.colors ?? Uint32List.fromList([request.color]),
      fillCounts: request.fillCounts ?? Uint32List.fromList([request.counts.length]),
      scale: request.scale,
      preferGpu: preferGpu,
    );
    if (result == null) return null;
    final decoded = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      result.pixels,
      result.width,
      result.height,
      ui.PixelFormat.rgba8888,
      decoded.complete,
    );
    return VelloResult(ImageSurface(await decoded.future, gpu: result.gpu), result.left, result.top);
  }
}

class VelloLayer {
  const VelloLayer(this.blend, this.fillStart, this.fillEnd, this.contourStart, this.contourEnd);

  final ui.BlendMode blend;
  final int fillStart;
  final int fillEnd;
  final int contourStart;
  final int contourEnd;

  @override
  bool operator ==(Object other) =>
      other is VelloLayer && other.blend == blend && other.fillStart == fillStart && other.fillEnd == fillEnd &&
      other.contourStart == contourStart && other.contourEnd == contourEnd;

  @override
  int get hashCode => Object.hash(blend, fillStart, fillEnd, contourStart, contourEnd);
}

class VelloInk {
  VelloInk._(this.points, this.counts, this.colors, this.fillCounts, this.layers);

  final Float32List points;
  final Uint32List counts;
  final Uint32List colors;
  final Uint32List fillCounts;
  final List<VelloLayer> layers;
  late final revision = Object();
  late final Uint32List contourOffsets = _contourOffsets();

  Uint32List _contourOffsets() {
    final offsets = Uint32List(counts.length + 1);
    for (var i = 0; i < counts.length; i++) {
      offsets[i + 1] = offsets[i] + counts[i] * 2;
    }
    return offsets;
  }

  late final ui.Rect pointBounds = _pointBounds();

  ui.Rect _pointBounds() {
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (var i = 0; i < points.length; i += 2) {
      left = math.min(left, points[i]);
      top = math.min(top, points[i + 1]);
      right = math.max(right, points[i]);
      bottom = math.max(bottom, points[i + 1]);
    }
    return ui.Rect.fromLTRB(left, top, right, bottom);
  }

  late final Float32List contourBounds = _contourBounds();

  Float32List _contourBounds() {
    final bounds = Float32List(counts.length * 4);
    for (var c = 0; c < counts.length; c++) {
      var left = double.infinity, top = double.infinity;
      var right = double.negativeInfinity, bottom = double.negativeInfinity;
      for (var i = contourOffsets[c]; i < contourOffsets[c + 1]; i += 2) {
        left = math.min(left, points[i]);
        top = math.min(top, points[i + 1]);
        right = math.max(right, points[i]);
        bottom = math.max(bottom, points[i + 1]);
      }
      bounds
        ..[c * 4] = left
        ..[c * 4 + 1] = top
        ..[c * 4 + 2] = right
        ..[c * 4 + 3] = bottom;
    }
    return bounds;
  }

  late final Float32List layerBounds = _layerBounds();

  Float32List _layerBounds() {
    final bounds = Float32List(layers.length * 4);
    final boxes = contourBounds;
    for (var l = 0; l < layers.length; l++) {
      final layer = layers[l];
      var left = double.infinity, top = double.infinity;
      var right = double.negativeInfinity, bottom = double.negativeInfinity;
      for (var i = layer.contourStart * 4; i < layer.contourEnd * 4; i += 4) {
        left = math.min(left, boxes[i]);
        top = math.min(top, boxes[i + 1]);
        right = math.max(right, boxes[i + 2]);
        bottom = math.max(bottom, boxes[i + 3]);
      }
      bounds
        ..[l * 4] = left
        ..[l * 4 + 1] = top
        ..[l * 4 + 2] = right
        ..[l * 4 + 3] = bottom;
    }
    return bounds;
  }

  static const maxLayers = 64;

  static VelloInk? of(
    Mesh mesh,
    List<StyleRun>? styles, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    bool darkPaper = false,
    bool frame = false,
    int layerLimit = maxLayers,
    int contourLimit = _maxContours,
  }) {
    final hasOutlines = mesh.outlineCounts.isNotEmpty;
    if (hasOutlines && (styles == null || styles.isEmpty || styles.every((r) => r.outlineCount > 0))) {
      return _ofOutlines(
        mesh,
        styles,
        overlap: overlap,
        darkPaper: darkPaper,
        frame: frame,
        layerLimit: layerLimit,
        contourLimit: contourLimit,
      );
    }
    return _ofMixed(
      mesh,
      styles,
      overlap: overlap,
      darkPaper: darkPaper,
      frame: frame,
      layerLimit: layerLimit,
      contourLimit: contourLimit,
    );
  }

  static VelloTint? tintOf(ui.BlendMode blend, int color) => switch (blend) {
    ui.BlendMode.darken => VelloTint.darken,
    ui.BlendMode.multiply => VelloTint.multiply,
    _ => color >>> 24 == 0xff ? null : VelloTint.normal,
  };

  List<(ui.Path, ui.Paint)> highlighterPaths() {
    final paths = <(ui.Path, ui.Paint)>[];
    for (final layer in layers) {
      var contour = layer.contourStart;
      for (var f = layer.fillStart; f < layer.fillEnd; f++) {
        final end = contour + fillCounts[f];
        if (tintOf(layer.blend, colors[f]) != null) {
          final path = ui.Path();
          for (var c = contour; c < end; c++) {
            path.addPolygon([
              for (var i = contourOffsets[c]; i < contourOffsets[c + 1]; i += 2) ui.Offset(points[i], points[i + 1]),
            ], true);
          }
          paths.add((path, ui.Paint()..color = ui.Color(colors[f])..blendMode = layer.blend));
        }
        contour = end;
      }
    }
    return paths;
  }

  static (int, ui.BlendMode) _runPaint(StyleRun run, HighlighterOverlap overlap, bool darkPaper) =>
      inkPaint(run.color, highlighter: run.isHighlighter, darkPaper: darkPaper, overlap: overlap);

  static VelloInk? _ofOutlines(
    Mesh mesh,
    List<StyleRun>? styles, {
    required HighlighterOverlap overlap,
    required bool darkPaper,
    required bool frame,
    required int layerLimit,
    required int contourLimit,
  }) {
    final source = mesh.outlinePoints, sourceCounts = mesh.outlineCounts;
    final colors = <int>[];
    final fillCounts = <int>[];
    final layers = <VelloLayer>[];
    var layerBlend = ui.BlendMode.srcOver;
    var layerFill = 0, layerContour = 0;
    var totalContours = 0, totalFloats = 0;
    var contiguous = true, expectedContour = 0, expectedPoint = 0;

    void endLayer() {
      if (colors.length > layerFill) {
        layers.add(VelloLayer(layerBlend, layerFill, colors.length, layerContour, totalContours));
      }
      layerFill = colors.length;
      layerContour = totalContours;
    }

    bool scanRun(int color, ui.BlendMode blend, int contourStart, int contourCount, int pointStart) {
      final before = totalContours;
      var at = pointStart;
      final end = math.min(contourStart + contourCount, sourceCounts.length);
      for (var c = contourStart; c < end; c++) {
        final n = sourceCounts[c];
        final floats = n * 2;
        if (n >= 3 && at + floats <= source.length) {
          if (contiguous) {
            if (c == expectedContour && at == expectedPoint) {
              expectedContour++;
              expectedPoint += floats;
            } else {
              contiguous = false;
            }
          }
          totalContours++;
          totalFloats += floats;
          if (!frame && totalFloats > maxFloats) return false;
        } else {
          contiguous = false;
        }
        at += floats;
      }
      if (totalContours == before) return true;
      if (blend != layerBlend || blend != ui.BlendMode.srcOver) {
        if (colors.length > layerFill) {
          layers.add(VelloLayer(layerBlend, layerFill, colors.length, layerContour, before));
          if (!frame &&
              (layers.length > layerLimit ||
                  before - layerContour > contourLimit)) {
            return false;
          }
        }
        layerFill = colors.length;
        layerContour = before;
        layerBlend = blend;
      }
      colors.add(color);
      fillCounts.add(totalContours - before);
      if (!frame && totalContours - layerContour > contourLimit) return false;
      if (blend != ui.BlendMode.srcOver) {
        endLayer();
        if (!frame && layers.length > layerLimit) return false;
      }
      return true;
    }

    if (styles == null || styles.isEmpty) {
      if (!scanRun(DrawingPresets.darkInk, ui.BlendMode.srcOver, 0, sourceCounts.length, 0)) return null;
    } else {
      for (final run in styles) {
        final (color, blend) = _runPaint(run, overlap, darkPaper);
        if (!scanRun(color, blend, run.outlineStart, run.outlineCount, run.outlinePointStart)) return null;
      }
    }
    endLayer();
    if (totalContours == 0 ||
        (!frame &&
            (layers.length > layerLimit ||
                totalFloats > maxFloats ||
                layers.any(
                  (l) => l.contourEnd - l.contourStart > contourLimit,
                )))) {
      return null;
    }
    if (contiguous) {
      final pts = expectedPoint == source.length ? source : Float32List.sublistView(source, 0, expectedPoint);
      final cnts = expectedContour == sourceCounts.length
          ? sourceCounts
          : Uint32List.sublistView(sourceCounts, 0, expectedContour);
      return VelloInk._(pts, cnts, Uint32List.fromList(colors), Uint32List.fromList(fillCounts),
          List.unmodifiable(layers));
    }
    final pts = Float32List(totalFloats);
    final cnts = Uint32List(totalContours);
    var dstFloat = 0, dstContour = 0;
    void copyRun(int contourStart, int contourCount, int pointStart) {
      var at = pointStart;
      final end = math.min(contourStart + contourCount, sourceCounts.length);
      for (var c = contourStart; c < end; c++) {
        final n = sourceCounts[c];
        final floats = n * 2;
        if (n >= 3 && at + floats <= source.length) {
          pts.setRange(dstFloat, dstFloat + floats, source, at);
          cnts[dstContour++] = n;
          dstFloat += floats;
        }
        at += floats;
      }
    }
    if (styles == null || styles.isEmpty) {
      copyRun(0, sourceCounts.length, 0);
    } else {
      for (final run in styles) {
        copyRun(run.outlineStart, run.outlineCount, run.outlinePointStart);
      }
    }
    return VelloInk._(pts, cnts, Uint32List.fromList(colors), Uint32List.fromList(fillCounts),
        List.unmodifiable(layers));
  }

  static VelloInk? _ofMixed(
    Mesh mesh,
    List<StyleRun>? styles, {
    required HighlighterOverlap overlap,
    required bool darkPaper,
    required bool frame,
    required int layerLimit,
    required int contourLimit,
  }) {
    final points = <double>[];
    final counts = <int>[];
    final colors = <int>[];
    final fillCounts = <int>[];
    final layers = <VelloLayer>[];
    final hasOutlines = mesh.outlineCounts.isNotEmpty;
    var layerBlend = ui.BlendMode.srcOver;
    var layerFill = 0, layerContour = 0;

    void endLayer() {
      if (colors.length > layerFill) {
        layers.add(VelloLayer(layerBlend, layerFill, colors.length, layerContour, counts.length));
      }
      layerFill = colors.length;
      layerContour = counts.length;
    }

    void fill(int color, ui.BlendMode blend, {required bool outlines, int contourStart = 0, int contourCount = 0,
      int pointStart = 0,
      int indexStart = 0,
      int indexCount = 0,
      bool separateTriangles = false,
    }) {
      final before = counts.length;
      if (outlines) {
        final source = mesh.outlinePoints, sourceCounts = mesh.outlineCounts;
        var at = pointStart;
        final end = math.min(contourStart + contourCount, sourceCounts.length);
        for (var c = contourStart; c < end; c++) {
          final n = sourceCounts[c];
          if (n >= 3 && at + n * 2 <= source.length) {
            points.addAll(Float32List.sublistView(source, at, at + n * 2));
            counts.add(n);
          }
          at += n * 2;
        }
      } else {
        final v = mesh.vertices, indices = mesh.indices;
        final end = math.min(indexStart + indexCount, indices.length);
        for (var i = indexStart; i + 3 <= end; i += 3) {
          final a = indices[i] * 2, b = indices[i + 1] * 2, c = indices[i + 2] * 2;
          if (math.max(a, math.max(b, c)) + 1 >= v.length) continue;
          final area = (v[b] - v[a]) * (v[c + 1] - v[a + 1]) - (v[b + 1] - v[a + 1]) * (v[c] - v[a]);
          if (area == 0 || !area.isFinite) continue;
          final (p, q) = area > 0 ? (b, c) : (c, b);
          points.addAll([v[a], v[a + 1], v[p], v[p + 1], v[q], v[q + 1]]);
          counts.add(3);
        }
      }
      if (counts.length == before) return;
      if (blend != layerBlend || blend != ui.BlendMode.srcOver) {
        if (colors.length > layerFill) {
          layers.add(VelloLayer(layerBlend, layerFill, colors.length, layerContour, before));
        }
        layerFill = colors.length;
        layerContour = before;
        layerBlend = blend;
      }
      if (separateTriangles) {
        for (var i = before; i < counts.length; i++) {
          colors.add(color);
          fillCounts.add(1);
        }
      } else {
      colors.add(color);
      fillCounts.add(counts.length - before);
      }
      if (blend != ui.BlendMode.srcOver) endLayer();
    }

    if (styles == null || styles.isEmpty) {
      fill(DrawingPresets.darkInk, ui.BlendMode.srcOver, outlines: hasOutlines,
          contourCount: mesh.outlineCounts.length, indexCount: mesh.indices.length);
    } else {
      for (final run in styles) {
        final outlines = hasOutlines && run.outlineCount > 0;
        if (!frame && !outlines && run.color >>> 24 != 0xff) return null;
        final (color, blend) = _runPaint(run, overlap, darkPaper);
        fill(color, blend, outlines: outlines, contourStart: run.outlineStart, contourCount: run.outlineCount,
          pointStart: run.outlinePointStart,
          indexStart: run.indexStart,
          indexCount: run.indexCount,
          separateTriangles:
              !outlines && !run.isHighlighter && run.color >>> 24 != 0xff,
        );
      }
    }
    endLayer();
    if (counts.isEmpty ||
        (!frame &&
            (layers.length > layerLimit ||
                points.length > maxFloats ||
                layers.any(
                  (l) => l.contourEnd - l.contourStart > contourLimit,
                )))) {
      return null;
    }
    return VelloInk._(Float32List.fromList(points), Uint32List.fromList(counts), Uint32List.fromList(colors),
        Uint32List.fromList(fillCounts), List.unmodifiable(layers));
  }

  static const maxFloats = 400000;
  static const _maxContours = 1024;

  static List<(Mesh, List<StyleRun>?)> split(Mesh mesh, List<StyleRun>? styles) {
    final points = mesh.outlinePoints, counts = mesh.outlineCounts;
    if ((counts.length <= _maxContours && points.length <= maxFloats) ||
        styles == null || styles.isEmpty || styles.any((run) => run.outlineCount == 0)) {
      return [(mesh, styles)];
    }
    final pieces = <(Mesh, List<StyleRun>?)>[];
    var runs = <StyleRun>[];
    var firstContour = 0, firstPoint = 0, contours = 0, floats = 0;

    void endPiece(int contour, int point) {
      pieces.add((
        Mesh(
          vertices: Float32List(0),
          indices: Uint32List(0),
          outlinePoints: Float32List.sublistView(points, firstPoint, point),
          outlineCounts: Uint32List.sublistView(counts, firstContour, contour),
        ),
        runs,
      ));
      runs = [];
      firstContour = contour;
      firstPoint = point;
      contours = floats = 0;
    }

    for (final run in styles) {
      var start = run.outlineStart, startPoint = run.outlinePointStart, point = startPoint;
      final end = start + run.outlineCount;

      void endRun(int contour) {
        if (contour == start) return;
        runs.add(StyleRun(
          color: run.color,
          isHighlighter: run.isHighlighter,
          indexStart: 0,
          indexCount: 0,
          outlineStart: start - firstContour,
          outlineCount: contour - start,
          outlinePointStart: startPoint - firstPoint,
          bounds: run.bounds,
        ));
        start = contour;
        startPoint = point;
      }

      for (var contour = start; contour < end; contour++) {
        final size = counts[contour] * 2;
        if (contours > 0 && (contours == _maxContours || floats + size > maxFloats)) {
          endRun(contour);
          endPiece(contour, point);
        }
        contours++;
        floats += size;
        point += size;
      }
      endRun(end);
    }
    endPiece(counts.length, points.length);
    return pieces;
  }

  bool same(VelloInk other) {
    if (identical(this, other)) return true;
    if (points.length != other.points.length || counts.length != other.counts.length ||
        colors.length != other.colors.length || layers.length != other.layers.length) {
      return false;
    }
    for (var i = 0; i < layers.length; i++) {
      if (layers[i] != other.layers[i]) return false;
    }
    for (var i = 0; i < colors.length; i++) {
      if (colors[i] != other.colors[i] || fillCounts[i] != other.fillCounts[i]) return false;
    }
    for (var i = 0; i < counts.length; i++) {
      if (counts[i] != other.counts[i]) return false;
    }
    for (var i = 0; i < points.length; i++) {
      if (points[i] != other.points[i]) return false;
    }
    return true;
  }
}

typedef _Cell = (int, int)?;
typedef _Job = ({BigInt tile, int version, double scale, _Cell cell, ui.Offset phase});

class _Piece {
  _Piece(this.surface, this.source, this.destination, this.blend);

  final VelloSurface surface;
  final ui.Rect source;

  final ui.Rect destination;
  final ui.BlendMode blend;
}

class _Entry {
  _Entry(this.pieces)
      : failed = false,
        retryAbove = null,
        bytes = pieces.fold(0, (sum, p) => sum + p.surface.width * p.surface.height * 4);
  _Entry.empty()
      : pieces = const [],
        failed = false,
        retryAbove = null,
        bytes = 0;
  _Entry.failed({this.retryAbove})
      : pieces = const [],
        failed = true,
        bytes = 0;

  final List<_Piece> pieces;
  final bool failed;
  final int? retryAbove;
  final int bytes;
  late final _Job job;
  int used = 0;

  void dispose() {
    for (final piece in pieces) {
      piece.surface.dispose();
    }
  }
}

typedef _ContourIndex = ({ui.Rect bounds, Uint32List starts, Float64List boxes});

class _Ink {
  _Ink(
    this.ink,
    this.version, {
    required this.contentGeneration,
    required this.overlap,
    required this.darkPaper,
  });

  _ContourIndex _measure() {
    final points = ink.points, counts = ink.counts;
    final starts = Uint32List(counts.length);
    final boxes = Float64List(counts.length * 4);
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    var start = 0;
    for (var i = 0; i < counts.length; i++) {
      starts[i] = start;
      var l = double.infinity, t = double.infinity;
      var r = double.negativeInfinity, b = double.negativeInfinity;
      for (var p = start; p < start + counts[i]; p++) {
        final x = points[p * 2], y = points[p * 2 + 1];
        l = math.min(l, x);
        r = math.max(r, x);
        t = math.min(t, y);
        b = math.max(b, y);
      }
      boxes.setAll(i * 4, [l, t, r, b]);
      left = math.min(left, l);
      top = math.min(top, t);
      right = math.max(right, r);
      bottom = math.max(bottom, b);
      start += counts[i];
    }
    return (bounds: ui.Rect.fromLTRB(left, top, right, bottom), starts: starts, boxes: boxes);
  }

  final VelloInk ink;
  int version;
  int? viewRevision;
  Transform? placement;
  final BigInt? contentGeneration;
  final HighlighterOverlap overlap;
  final bool darkPaper;
  _ContourIndex? _measured;
  _ContourIndex get contours => _measured ??= _measure();
  ui.Rect get bounds => contours.bounds;

  final levels = <double, Map<_Cell, _Entry>>{};
  double? scale;
  bool visible = true;
  int seen = 0;
  int planStamp = 0;
  double planTarget = 0;

  bool still = true;
}

class _PlanTile {
  _PlanTile({
    required this.distSq,
    required this.covered,
    required this.shown,
    required this.whole,
    required this.keptEntry,
    required this.hasMissingWhole,
    required this.kept,
    required this.missing,
    required this.cost,
    required this.tile,
    required this.scale,
    required this.target,
    required this.phase,
    required this.onScreen,
    required this.ink,
  });

  final double distSq;
  final bool covered;
  final List<_Entry>? shown;
  final bool whole;
  final _Entry? keptEntry;
  final bool hasMissingWhole;
  final List<_Entry>? kept;
  final List<_Job>? missing;
  final int cost;
  final VisibleTile tile;
  final double scale;
  final double target;
  final ui.Offset phase;
  final List<_Cell>? onScreen;
  final _Ink ink;

  bool get isComplete => whole ? !hasMissingWhole : (missing == null || missing!.isEmpty);
}

class VelloStyle {
  const VelloStyle({this.overlap = HighlighterOverlap.blend, this.darkPaper = const {}});

  final HighlighterOverlap overlap;
  final Set<BigInt> darkPaper;
}

typedef InkPages = ({List<ui.Rect> rects, Map<BigInt, int> of});

const InkPages noPages = (rects: [], of: {});

typedef InkPose = (double x, double y, double xx, double xy, double yx, double yy);

InkPose geometryAt(double x, double y, double angle, double scale) {
  final (cos, sin) = angle == 0 ? (scale, 0.0) : (scale * math.cos(angle), scale * math.sin(angle));
  return (x, y, cos, -sin, sin, cos);
}

class VelloFloating {
  const VelloFloating(this.pieces,
      {required this.at, required this.angle, required this.scale, this.stretch, this.box = ui.Rect.zero});

  final List<VisibleTile> pieces;
  final ui.Offset at;
  final double angle;
  final double scale;
  final Stretch? stretch;
  final ui.Rect box;

  InkPose get pose => poseAt(at);

  InkPose get geometryPose => geometryAt(at.dx, at.dy, angle, scale);

  InkPose poseAt(ui.Offset at) {
    final pose = geometryAt(at.dx, at.dy, angle, scale);
    if (stretch case Stretch(:final x, :final y)) {
      return (at.dx, at.dy, pose.$3 * x, pose.$4 * y, pose.$5 * x, pose.$6 * y);
    }
    return pose;
  }
}

class VelloTiles implements PictureHolder {
  VelloTiles(
    this.frames, {
    this.preferGpu = true,
    VelloRasterizer? rasterizer,
    PictureMemory? memory,
    this.settleDelay = const Duration(milliseconds: 150),
    int maxActive = 2,
  }) : rasterizer = rasterizer ?? BridgeRasterizer(preferGpu: preferGpu),
       memory = memory ?? PictureMemory() {
    this.memory.join(this, onResume: _plan);
    _scheduler = VelloScheduler<_Job>(frames.work, _execute, maxActive: maxActive);
  }

  final FrameOwner frames;
  final bool preferGpu;
  final VelloRasterizer rasterizer;
  final PictureMemory memory;
  final Duration settleDelay;
  late final VelloScheduler<_Job> _scheduler;

  static const _side = 1024;
  static const _cellPx = 512;
  static const _marginPx = 2.0;
  static const _aheadPx = 128.0;
  static const _maxCells = 256;
  static const _keptHidden = 128;
  static const _maxEntries = 4096;

  final _inks = <BigInt, _Ink>{};
  Set<BigInt> _floatingIds = const {};
  void Function()? onRetainedLost;
  List<VisibleTile> _visible = const [];
  double _ratio = 1;
  ui.Size _viewport = ui.Size.zero;
  bool _moving = false;
  Timer? _settle;
  bool _disposed = false;
  bool _notifying = false;
  bool _planning = false;
  final _pendingWanted = <_Job>{};
  final _making = <_Job, int>{};
  final _stretched = <BigInt>{};
  bool _screenImperfect = false;
  bool _readyToRedraw = false;
  bool _moreWanted = false;
  bool _moreAhead = false;
  int _clock = 0;
  int _versions = 0;
  int _bytes = 0;
  int _entries = 0;

  int _draws = 0;
  int _gpuDraws = 0;
  int _cpuDraws = 0;
  int _frameGpuDraws = 0;
  int _frameCpuDraws = 0;
  int _frameMisses = 0;
  int _started = 0;
  int _stale = 0;
  int _evictions = 0;
  int _lastPlanUs = 0;

  VelloPresentationPath get activePath {
    if (_frameGpuDraws > 0) {
      return (_frameCpuDraws > 0 || _frameMisses > 0)
          ? VelloPresentationPath.mixed
          : VelloPresentationPath.gpuReadback;
    }
    if (_frameCpuDraws > 0) {
      return _frameMisses > 0
          ? VelloPresentationPath.mixed
          : VelloPresentationPath.cpuReadback;
    }
    return VelloPresentationPath.unavailable;
  }

  int get debugDraws => _draws;

  int get debugGpuDraws => _gpuDraws;

  int get debugCpuDraws => _cpuDraws;

  int get debugJobs => _started;

  ui.Rect? get debugLiveBounds => _inks[liveId]?._measured?.bounds;

  int get debugStale => _stale;

  int get debugEvictions => _evictions;

  int get debugLastPlanUs => _lastPlanUs;

  @override
  int get bytes => _making.values.fold(_bytes, (sum, bytes) => sum + bytes);

  Kept _keptOf(_Job job) => switch (_ranks[job]) {
    null => Kept.spare,
    _ahead => Kept.near,
    _ => Kept.shown,
  };

  @override
  void letGo(Kept rank, int bytes) {
    final most = _bytes - bytes;
    for (final ink in _inks.values) {
      for (final MapEntry(key: level, value: cells) in ink.levels.entries.toList()) {
        for (final MapEntry(key: cell, value: entry) in cells.entries.toList()) {
          if (_bytes <= most) return;
          if (entry.bytes > 0 && _keptOf(entry.job) == rank) _remove(ink, level, cell, entry);
        }
      }
    }
  }

  int get debugPending => _scheduler.running + _scheduler.waiting;

  bool get moving => _moving;

  bool get leftToTexture => false;

  set floating(VelloFloating? value) {
    _floatingIds = value == null ? const {} : {for (final p in value.pieces) p.id};
  }

  int? _viewRevision;

  void showView(int? revision, {InkPose? rested, InkMark? mark, InkPages pages = noPages}) {
    _viewRevision = revision;
  }

  bool paintFloating() => false;

  bool get canPaintFloating => false;

  void prepareFloating() {}

  static final floatingId = BigInt.from(-2);

  int get ready {
    var count = 0;
    for (final tile in _visible) {
      final ink = _inks[tile.id];
      if (ink != null && _cover(ink, tile.transform, _ratio, interim: false) != null) count++;
    }
    return count;
  }

  int get gpuTiles {
    var count = 0;
    for (final ink in _inks.values) {
      for (final cells in ink.levels.values) {
        count += cells.values.where((e) => e.pieces.any((p) => p.surface.gpu)).length;
      }
    }
    return count;
  }

  set viewport(ui.Size size) {
    if (size == _viewport || _disposed) return;
    _viewport = size;
    if (_planning) return;
    _planning = true;
    scheduleMicrotask(() {
      _planning = false;
      _plan();
    });
  }

  static final liveId = BigInt.from(-1);

  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {
    if (_disposed) return;
    _frameGpuDraws = 0;
    _frameCpuDraws = 0;
    _frameMisses = 0;
    _clock++;
    var moving = ratio != _ratio && _visible.isNotEmpty;
    var lostGeneration = false;
    _ratio = ratio;
    var visibleKnown = 0;
    var liveSeen = false;
    for (final tile in visible) {
      final id = tile.id;
      final live = id == liveId;
      if (live) liveSeen = true;
      final mesh = tile.changedMesh;
      final dark = style.darkPaper.contains(id);
      var ink = _inks[id];
      if (mesh != null) {
        final gen = tile.contentGeneration;
        final sameGen = !live &&
            ink != null &&
            gen != null &&
            ink.contentGeneration == gen &&
            ink.overlap == style.overlap &&
            ink.darkPaper == dark;
        if (sameGen) {
          ink.still = true;
        } else {
          final content = VelloInk.of(mesh, tile.changedStyles, overlap: style.overlap, darkPaper: dark);
          if (content == null) {
            _drop(id);
            continue;
          }
          final sameContent = ink != null &&
              ink.contentGeneration == gen &&
              ink.overlap == style.overlap &&
              ink.darkPaper == dark &&
              ink.ink.same(content);
          if (sameContent) {
            ink.still = true;
          } else {
            _drop(id);
            ink = _Ink(content, ++_versions, contentGeneration: gen, overlap: style.overlap, darkPaper: dark)
              ..still = !live;
            _inks[id] = ink;
          }
        }
      } else if (tile.clonedFrom case final srcId?
          when !live &&
              (ink == null ||
                  ink.contentGeneration != tile.contentGeneration)) {
        final src = _inks[srcId];
        if (src != null && src.overlap == style.overlap && src.darkPaper == dark) {
          _drop(id);
          ink = _Ink(
            src.ink,
            ++_versions,
            contentGeneration: tile.contentGeneration,
            overlap: style.overlap,
            darkPaper: dark,
          )..still = true;
          _inks[id] = ink;
        }
      }
      if (tile.contentGeneration case final generation?
          when ink != null && ink.contentGeneration != generation) {
        _drop(id);
        lostGeneration = true;
        continue;
      }
      if (ink == null) continue;
      final scale = tile.transform.scale * ratio;
      if (ink.visible && ink.scale != null && ink.scale != scale) moving = true;
      final previous = ink.placement;
      if (!live && _viewRevision != null && ink.viewRevision == _viewRevision &&
          ink.scale == scale && previous != null && previous != tile.transform) {
        final dx = (tile.transform.translateX - previous.translateX) * ratio;
        final dy = (tile.transform.translateY - previous.translateY) * ratio;
        if ((dx != dx.roundToDouble() || dy != dy.roundToDouble()) &&
            _rasterPhase(ink, tile.transform, scale) != _pixelPhase(tile.transform)) {
          _clearRasters(ink);
          ink.version = ++_versions;
        }
      }
      if (ink.seen != _clock) visibleKnown++;
      ink
        ..viewRevision = _viewRevision
        ..placement = tile.transform
        ..visible = true
        ..scale = scale
        ..seen = _clock;
    }
    if (!liveSeen && _inks.containsKey(liveId)) _drop(liveId);
    _visible = visible;
    if (visibleKnown < _inks.length) {
      for (final ink in _inks.values) {
        if (ink.seen != _clock) ink.visible = false;
      }
      _forgetHidden();
    }
    _settle?.cancel();
    _moving = moving;
    if (moving) {
      _settle = Timer(settleDelay, () {
        _moving = false;
        _plan();
        _notify();
      });
    }
    _plan();
    if (lostGeneration) onRetainedLost?.call();
  }

  bool get directEligible => false;

  bool get coversCommittedWithTexture => false;

  bool get textureOutdated => false;

  ui.Rect? get keptByTexture => null;

  Matrix4? get pictureMoved => null;

  List<PageGlow> get glow => const [];

  set glow(List<PageGlow> value) {}

  List<VisibleTile> get addedInk => const [];

  bool get showsFloating => false;

  InkPose? get draggedPose => null;

  bool hasRetainedInk(
    BigInt id, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    bool darkPaper = false,
  }) {
    final ink = _inks[id];
    return ink != null && ink.overlap == overlap && ink.darkPaper == darkPaper;
  }

  bool hasRetainedGeneration(
    BigInt id,
    BigInt generation, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    bool darkPaper = false,
  }) =>
      _inks[id]?.contentGeneration == generation &&
      hasRetainedInk(id, overlap: overlap, darkPaper: darkPaper);

  VelloInk? inkOf(BigInt id) {
    final ink = _inks[id];
    return ink != null && ink.visible ? ink.ink : null;
  }

  void beginScreen() {
    _screenImperfect = false;
    _readyToRedraw = false;
    _stretched.clear();
  }

  void markScreenImperfect() => _screenImperfect = true;

  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) {
    final ink = _inks[tile.id];
    return ink != null && ink.visible && _cover(ink, tile.transform, ratio, interim: interim) != null;
  }

  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    final ink = _inks[tile.id];
    if (ink == null || !ink.visible) {
      _frameMisses++;
      return false;
    }
    final cover = _cover(ink, tile.transform, ratio, interim: interim);
    if (cover == null) {
      _frameMisses++;
      return false;
    }
    final t = tile.transform;
    final scale = t.scale * ratio, dx = t.translateX * ratio, dy = t.translateY * ratio;
    double x(double content) => ((dx + content * scale).roundToDouble() - dx) / scale;
    double y(double content) => ((dy + content * scale).roundToDouble() - dy) / scale;
    for (final entry in cover) {
      entry.used = _clock;
      if (entry.job.scale != scale) _stretched.add(tile.id);
      for (final piece in entry.pieces) {
        _draws++;
        if (piece.surface.gpu) {
          _gpuDraws++;
          _frameGpuDraws++;
        } else {
          _cpuDraws++;
          _frameCpuDraws++;
        }
        final d = piece.destination;
        piece.surface.draw(canvas, piece.source,
            entry.job.cell == null ? d : ui.Rect.fromLTRB(x(d.left), y(d.top), x(d.right), y(d.bottom)),
            blend: piece.blend);
      }
    }
    return true;
  }

  ui.Rect _need(_Ink ink, Transform transform, double scale, {double ahead = 0}) {
    if (_viewport.isEmpty) return ink.bounds;
    final s = transform.scale;
    final view = ui.Rect.fromLTRB(
      -transform.translateX / s,
      -transform.translateY / s,
      (_viewport.width - transform.translateX) / s,
      (_viewport.height - transform.translateY) / s,
    ).inflate(ahead / scale);
    if (!view.overlaps(ink.bounds)) return ui.Rect.zero;
    return view.intersect(ink.bounds);
  }

  static bool _whole(_Ink ink, double scale) =>
      ink.bounds.width * scale + 4 <= _side && ink.bounds.height * scale + 4 <= _side;

  ui.Offset _rasterPhase(_Ink ink, Transform transform, double target) {
    final cached = ink.levels[target];
    if (cached != null) return cached.values.first.job.phase;
    for (final job in _scheduler.runningJobs) {
      if (job.version == ink.version && job.scale == target) return job.phase;
    }
    return _pixelPhase(transform);
  }

  ui.Offset _pixelPhase(Transform transform) {
    final x = transform.translateX * _ratio, y = transform.translateY * _ratio;
    if (!x.isFinite || !y.isFinite) return ui.Offset.zero;
    return ui.Offset(x - x.roundToDouble(), y - y.roundToDouble());
  }

  static List<_Cell>? _cellsBounds(_Ink ink, double scale, double nL, double nT, double nR, double nB,
      {ui.Offset? phase}) {
    if (_whole(ink, scale)) return const [null];
    final size = _cellPx / scale;
    final shift = (phase ?? ink.levels[scale]!.values.first.job.phase) / scale;
    final c0 = ((nL + shift.dx) / size).floor(), c1 = math.max(c0, ((nR + shift.dx) / size).ceil() - 1);
    final r0 = ((nT + shift.dy) / size).floor(), r1 = math.max(r0, ((nB + shift.dy) / size).ceil() - 1);
    if ((c1 - c0 + 1) * (r1 - r0 + 1) > _maxCells) return null;
    return [
      for (var r = r0; r <= r1; r++)
        for (var c = c0; c <= c1; c++) (c, r),
    ];
  }

  bool _hasVisibleSpan(Float32List points, Transform transform) {
    final middle = points.length ~/ 4 * 2;
    final span = ui.Rect.fromPoints(ui.Offset(points[0], points[1]), ui.Offset(points[middle], points[middle + 1]));
    if (span.isEmpty || !span.isFinite) return false;
    if (_viewport.isEmpty) return true;
    final invS = 1.0 / transform.scale;
    final view = ui.Rect.fromLTRB(
      -transform.translateX * invS,
      -transform.translateY * invS,
      (_viewport.width - transform.translateX) * invS,
      (_viewport.height - transform.translateY) * invS,
    );
    return view.isFinite && !view.intersect(span).isEmpty;
  }

  List<_Entry>? _cover(_Ink ink, Transform transform, double ratio, {required bool interim, double within = 4}) {
    final scale = transform.scale * ratio;
    if (!scale.isFinite || scale <= 0) return null;
    if (!ink.still && ink.levels.isEmpty && ink._measured == null && _hasVisibleSpan(ink.ink.points, transform)) {
      return null;
    }
    final b = ink.bounds;
    double nL = b.left, nT = b.top, nR = b.right, nB = b.bottom;
    if (!_viewport.isEmpty) {
      final invS = 1.0 / transform.scale;
      final vL = -transform.translateX * invS;
      final vT = -transform.translateY * invS;
      final vR = (_viewport.width - transform.translateX) * invS;
      final vB = (_viewport.height - transform.translateY) * invS;
      if (vR <= nL || vL >= nR || vB <= nT || vT >= nB) return const [];
      if (vL > nL) nL = vL;
      if (vT > nT) nT = vT;
      if (vR < nR) nR = vR;
      if (vB < nB) nB = vB;
    }
    if (nL >= nR || nT >= nB) return const [];
    if (ink.levels.isEmpty) return null;
    return _coverNeed(ink, scale, nL, nT, nR, nB, interim: interim, within: within)?.$1;
  }

  (List<_Entry>, double)? _coverNeed(
    _Ink ink,
    double scale,
    double nL,
    double nT,
    double nR,
    double nB, {
    required bool interim,
    double within = 4,
  }) {
    List<_Entry>? at(double level, Map<_Cell, _Entry> cells) {
      if (_whole(ink, level)) {
        final entry = cells[null];
        return (entry == null || entry.failed) ? null : [entry];
      }
      final wanted = _cellsBounds(ink, level, nL, nT, nR, nB);
      if (wanted == null) return null;
      final found = <_Entry>[];
      for (final cell in wanted) {
        final entry = cells[cell];
        if (entry == null || entry.failed) return null;
        found.add(entry);
      }
      return found;
    }

    final exactCells = ink.levels[scale];
    if (exactCells != null) {
      final exact = at(scale, exactCells);
      if (exact != null) return (exact, scale);
    }
    if (!interim) return null;

    final maxL = scale * within, minL = scale / within;
    if (ink.levels.length == 1) {
      final only = ink.levels.entries.first;
      final level = only.key;
      if (level != scale && level <= maxL && level >= minL) {
        final found = at(level, only.value);
        if (found != null) return (found, level);
      }
      return null;
    }

    double cost(double level) => level >= scale ? math.log(level / scale) : 2 * math.log(scale / level);
    List<_Entry>? bestFound;
    double bestLevel = 0;
    var bestCost = double.infinity;
    for (final e in ink.levels.entries) {
      final level = e.key;
      if (level == scale || level > maxL || level < minL) continue;
      final c = cost(level);
      if (c >= bestCost) continue;
      final found = at(level, e.value);
      if (found != null) {
        bestFound = found;
        bestLevel = level;
        bestCost = c;
      }
    }
    return bestFound == null ? null : (bestFound, bestLevel);
  }

  static double _level(double scale) => math.pow(2, (math.log(scale) / math.ln2).ceil()).toDouble();

  Map<_Job, int> _ranks = const {};
  static const _replaced = 1, _ahead = 2, _preview = 3, _target = 4;

  static int _estimateWhole(_Ink ink, double scale) {
    final b = ink.bounds;
    final w = math.min(b.width * scale + 4, _side.toDouble());
    final h = math.min(b.height * scale + 4, _side.toDouble());
    return (w * h * 4).ceil() * ink.ink.layers.length;
  }

  static int _estimate(_Ink ink, double scale, _Cell cell) {
    if (cell == null) return _estimateWhole(ink, scale);
    final rect = _cellRect(ink, scale, cell);
    final most = _cellPx + 2 * _marginPx;
    final layer = (math.min(rect.width * scale + 4, most) * math.min(rect.height * scale + 4, most) * 4).ceil();
    return layer * ink.ink.layers.length;
  }

  void _plan({_Job? finished}) {
    if (_disposed || memory.hidden) return;
    final planWatch = Stopwatch()..start();
    final hasViewport = !_viewport.isEmpty;
    final vpW = _viewport.width, vpH = _viewport.height;
    final centerX = vpW * 0.5, centerY = vpH * 0.5;
    final ranks = <_Job, int>{};
    void rank(_Entry entry, int value) {
      entry.used = _clock;
      final job = entry.job;
      if ((ranks[job] ?? 0) < value) ranks[job] = value;
    }

    final completeTiles = <_PlanTile>[];
    final incompleteTiles = <_PlanTile>[];
    final byteBudget = memory.inkLimit;
    _Entry? keptAt(_Ink ink, double scale, _Cell cell) {
      final entry = ink.levels[scale]?[cell];
      final limit = entry?.retryAbove;
      if (limit == null || byteBudget <= limit) return entry;
      _remove(ink, scale, cell, entry!);
      return null;
    }

    var bytes = 0;
    var need = 0;
    var anyUnacceptedCandidateShown = false;
    var anyNonWholeAccepted = false;
    for (final tile in _visible) {
      final ink = _inks[tile.id];
      if (ink == null || !ink.visible || !ink.still) continue;
      final transform = tile.transform;
      final s = transform.scale;
      final scale = s * _ratio;
      if (!scale.isFinite || scale <= 0) continue;
      final b = ink.bounds;
      double nL = b.left, nT = b.top, nR = b.right, nB = b.bottom;
      if (hasViewport) {
        final invS = 1.0 / s;
        final vL = -transform.translateX * invS;
        final vT = -transform.translateY * invS;
        final vR = (vpW - transform.translateX) * invS;
        final vB = (vpH - transform.translateY) * invS;
        if (vR <= nL || vL >= nR || vB <= nT || vT >= nB) continue;
        if (vL > nL) nL = vL;
        if (vT > nT) nT = vT;
        if (vR < nR) nR = vR;
        if (vB < nB) nB = vB;
      }
      if (nL >= nR || nT >= nB) continue;

      final coverRes = ink.levels.isEmpty ? null : _coverNeed(ink, scale, nL, nT, nR, nB, interim: true);
      final shown = coverRes?.$1;
      if (_moving && coverRes != null) {
        final level = coverRes.$2;
        if (level <= scale * 2 && level >= scale * 0.5) {
          for (final entry in shown!) {
            if (!ranks.containsKey(entry.job)) bytes += entry.bytes;
            rank(entry, _target);
          }
          continue;
        }
      }
      if (_moving && bytes >= byteBudget) continue;

      final target = _moving ? _level(scale) : scale;
      final mx = transform.translateX + (nL + nR) * 0.5 * s - centerX;
      final my = transform.translateY + (nT + nB) * 0.5 * s - centerY;
      final distSqRaw = mx * mx + my * my;
      final distSq = distSqRaw.isFinite ? distSqRaw : double.maxFinite;

      if (_whole(ink, target)) {
        final entry = keptAt(ink, target, null);
        final estimate = _estimateWhole(ink, target);
        final cost = entry?.bytes ?? estimate;
        need += estimate;
        final planTile = _PlanTile(
          distSq: distSq,
          covered: shown != null,
          shown: shown,
          whole: true,
          keptEntry: entry,
          hasMissingWhole: entry == null,
          kept: null,
          missing: null,
          cost: cost,
          tile: tile,
          scale: scale,
          target: target,
          phase: entry?.job.phase ?? _rasterPhase(ink, transform, target),
          onScreen: null,
          ink: ink,
        );
        if (entry != null) {
          completeTiles.add(planTile);
        } else {
          incompleteTiles.add(planTile);
        }
      } else {
        final phase = _rasterPhase(ink, transform, target);
        final onScreen = _cellsBounds(ink, target, nL, nT, nR, nB, phase: phase);
        if (onScreen == null) {
          if (shown != null) {
            for (final entry in shown) {
              rank(entry, _preview);
            }
          }
          continue;
        }
        final kept = <_Entry>[];
        final missing = <_Job>[];
        var cost = 0;
        for (final cell in onScreen) {
          final estimate = _estimate(ink, target, cell);
          need += estimate;
          if (keptAt(ink, target, cell) case final entry?) {
            kept.add(entry);
            cost += entry.bytes;
          } else {
            missing.add((tile: tile.id, version: ink.version, scale: target, cell: cell, phase: phase));
            cost += estimate;
          }
        }
        final planTile = _PlanTile(
          distSq: distSq,
          covered: shown != null,
          shown: shown,
          whole: false,
          keptEntry: null,
          hasMissingWhole: false,
          kept: kept,
          missing: missing,
          cost: cost,
          tile: tile,
          scale: scale,
          target: target,
          phase: phase,
          onScreen: onScreen,
          ink: ink,
        );
        if (missing.isEmpty) {
          completeTiles.add(planTile);
        } else {
          incompleteTiles.add(planTile);
        }
      }
    }
    if (completeTiles.length > 1) {
      completeTiles.sort((a, b) => a.distSq.compareTo(b.distSq));
    }

    final accepted = <_PlanTile>[];
    void acceptList(List<_PlanTile> list) {
      for (final t in list) {
        if (bytes + t.cost > byteBudget) {
          if (t.shown != null) anyUnacceptedCandidateShown = true;
          continue;
        }
        bytes += t.cost;
        accepted.add(t);
        t.ink
          ..planStamp = _clock
          ..planTarget = t.target;
        if (!t.whole) anyNonWholeAccepted = true;
        if (t.whole) {
          if (t.keptEntry case final entry?) rank(entry, _target);
        } else {
          for (final entry in t.kept!) {
            rank(entry, _target);
          }
        }
        if (t.shown case final shown?) {
          for (final entry in shown) {
            rank(entry, _replaced);
          }
        }
      }
    }

    acceptList(completeTiles);
    if (bytes < byteBudget && incompleteTiles.isNotEmpty) {
      if (incompleteTiles.length > 1) {
        incompleteTiles.sort((a, b) => a.distSq.compareTo(b.distSq));
      }
      acceptList(incompleteTiles);
    }

    if (anyUnacceptedCandidateShown && bytes < byteBudget) {
      void addPreviews(List<_PlanTile> list) {
        for (final t in list) {
          if (t.shown == null || t.ink.planStamp == _clock) continue;
          final shown = t.shown!;
          final size = shown.fold(0, (sum, e) => sum + (ranks.containsKey(e.job) ? 0 : e.bytes));
          if (bytes + size > byteBudget) continue;
          bytes += size;
          for (final entry in shown) {
            rank(entry, _preview);
          }
        }
      }

      addPreviews(completeTiles);
      addPreviews(incompleteTiles);
    }

    final maxWanted = _scheduler.maxWaiting;
    final wanted = <_Job>[];
    final ahead = <_Job>[];
    var moreWanted = false;
    var moreAhead = false;
    void addWanted(_PlanTile t) {
      if (t.whole) {
        if (!t.hasMissingWhole) return;
        if (wanted.length >= maxWanted) {
          moreWanted = true;
          return;
        }
        final job = (tile: t.tile.id, version: t.ink.version, scale: t.target, cell: null, phase: t.phase);
        ranks[job] = _target;
        wanted.add(job);
      } else {
        for (final job in t.missing!) {
          if (wanted.length >= maxWanted) {
            moreWanted = true;
            return;
          }
          ranks[job] = _target;
          wanted.add(job);
        }
      }
    }

    for (final t in accepted) {
      if (!t.covered && !t.isComplete) addWanted(t);
      if (moreWanted) break;
    }
    for (final t in accepted) {
      if (moreWanted) break;
      if (t.covered && !t.isComplete) addWanted(t);
    }
    for (final job in _scheduler.runningJobs) {
      if (job == finished) continue;
      final ink = _inks[job.tile];
      if (ink != null && ink.planStamp == _clock && ink.version == job.version && ink.planTarget == job.scale) {
        if ((ranks[job] ?? 0) < _target) ranks[job] = _target;
      }
    }

    var aheadBytes = 0;
    if (anyNonWholeAccepted && bytes < byteBudget) {
      for (final t in accepted) {
        if (bytes >= byteBudget) break;
        if (t.whole) continue;
        final area = _need(t.ink, t.tile.transform, t.scale, ahead: _aheadPx);
        final aheadCells = _cellsBounds(t.ink, t.target, area.left, area.top, area.right, area.bottom, phase: t.phase);
        if (aheadCells == null) continue;
        final onScreen = t.onScreen!;
        for (final cell in aheadCells) {
          if (onScreen.contains(cell)) continue;
          final job = (tile: t.tile.id, version: t.ink.version, scale: t.target, cell: cell, phase: t.phase);
          final entry = keptAt(t.ink, job.scale, job.cell);
          final size = entry?.bytes ?? _estimate(t.ink, job.scale, job.cell);
          if (bytes + size > byteBudget) continue;
          if (entry != null) {
            bytes += size;
            rank(entry, _ahead);
          } else if (wanted.length + ahead.length < maxWanted) {
            bytes += size;
            ranks[job] = _ahead;
            ahead.add(job);
            if (!_making.containsKey(job)) aheadBytes += size;
          } else {
            moreAhead = true;
          }
        }
      }
    }
    _ranks = ranks;
    if (!_moving) memory.inkNeed = need;
    _trim();
    if (ahead.isNotEmpty && !memory.room(aheadBytes, Kept.near)) {
      ranks.removeWhere((job, _) => ahead.contains(job));
      ahead.clear();
      moreAhead = false;
    }
    _scheduler.want(wanted, near: ahead);
    _moreWanted = moreWanted;
    _moreAhead = moreAhead;
    _pendingWanted
      ..clear()
      ..addAll(wanted)
      ..addAll(_scheduler.runningJobs.where((job) => job != finished && ranks[job] == _target));
    planWatch.stop();
    _lastPlanUs = planWatch.elapsedMicroseconds;
  }

  static ui.Rect _cellRect(_Ink ink, double scale, _Cell cell) {
    if (cell == null) return ink.bounds;
    final size = _cellPx / scale;
    final (c, r) = cell;
    return ui.Rect.fromLTWH(c * size, r * size, size, size);
  }

  bool _fresh(_Job job) => !_disposed && !memory.hidden && _inks[job.tile]?.version == job.version;

  Future<void> _run(_Job job) async {
    final ink = _inks[job.tile];
    if (ink == null || !_fresh(job)) return;
    _started++;
    final cell = job.cell;
    final scale = job.scale;
    final rect = cell == null ? null : _cellRect(ink, scale, cell).shift(-job.phase / scale);
    final origin = rect?.topLeft ??
        ui.Offset(
          ((ink.bounds.left * scale + job.phase.dx).floorToDouble() - job.phase.dx) / scale,
          ((ink.bounds.top * scale + job.phase.dy).floorToDouble() - job.phase.dy) / scale,
        );
    final area = rect == null ? ui.Rect.largest : ui.Rect.fromLTWH(0, 0, _cellPx.toDouble(), _cellPx.toDouble());
    final clip = rect?.inflate(_marginPx / scale);
    final pieces = <_Piece>[];
    var failed = false;
    for (final layer in ink.ink.layers) {
      final request = _request(ink, layer, origin, clip, scale);
      if (request == null) {
        failed = true;
        break;
      }
      if (request.counts.isEmpty) continue;
      final size = _outputBytes(request);
      final kept = _keptOf(job);
      if (!memory.room(size, kept) && kept != Kept.shown) {
        for (final piece in pieces) {
          piece.surface.dispose();
        }
        return;
      }
      _making[job] = (_making[job] ?? 0) + size;
      VelloResult? result;
      try {
        result = await rasterizer.raster(request);
      } on Object {
        result = null;
      }
      if (!_fresh(job)) {
        result?.surface.dispose();
        for (final piece in pieces) {
          piece.surface.dispose();
        }
        _stale++;
        return;
      }
      if (result == null) {
        failed = true;
        break;
      }
      final surface = result.surface;
      final pixels = ui.Rect.fromLTWH(result.left, result.top, surface.width.toDouble(), surface.height.toDouble());
      final shown = pixels.overlaps(area) ? pixels.intersect(area) : ui.Rect.zero;
      if (shown.isEmpty) {
        surface.dispose();
        continue;
      }
      pieces.add(_Piece(
        surface,
        shown.translate(-result.left, -result.top),
        ui.Rect.fromLTRB(
          origin.dx + shown.left / scale,
          origin.dy + shown.top / scale,
          origin.dx + shown.right / scale,
          origin.dy + shown.bottom / scale,
        ),
        layer.blend,
      ));
    }
    final _Entry entry;
    if (failed) {
      for (final piece in pieces) {
        piece.surface.dispose();
      }
      entry = _Entry.failed();
    } else {
      entry = pieces.isEmpty ? _Entry.empty() : _Entry(pieces);
    }
    entry.job = job;
    _making.remove(job);
    final byteBudget = memory.inkLimit;
    if (entry.bytes > byteBudget) {
      entry.dispose();
      _insert(ink, _Entry.failed(retryAbove: byteBudget)..job = job);
      return;
    }
    final kept = _keptOf(job);
    if (kept == Kept.spare && !memory.room(entry.bytes, kept)) {
      entry.dispose();
      _stale++;
      return;
    }
    _insert(ink, entry);
    _trim(ink, entry);
    memory.room(0, kept);
  }

  static int _outputBytes(VelloRequest request) {
    final VelloRequest(:points, :scale) = request;
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (var i = 0; i < points.length; i += 2) {
      left = math.min(left, points[i]);
      top = math.min(top, points[i + 1]);
      right = math.max(right, points[i]);
      bottom = math.max(bottom, points[i + 1]);
    }
    final width = (right * scale).ceil() - (left * scale).floor() + 2;
    final height = (bottom * scale).ceil() - (top * scale).floor() + 2;
    return width * height * 4;
  }

  void _insert(_Ink ink, _Entry entry) {
    final job = entry.job;
    if (ink.levels[job.scale]?[job.cell] case final old?) _remove(ink, job.scale, job.cell, old);
    ink.levels.putIfAbsent(job.scale, () => {})[job.cell] = entry..used = _clock;
    _bytes += entry.bytes;
    _entries++;
  }

  static VelloRequest? _request(_Ink ink, VelloLayer layer, ui.Offset origin, ui.Rect? clip, double scale) {
    final source = ink.ink;
    final (:starts, :boxes, bounds: _) = ink.contours;
    final points = <double>[];
    final counts = <int>[];
    final colors = <int>[];
    final fillCounts = <int>[];
    final part = InkPoints();
    var i = layer.contourStart;
    for (var f = layer.fillStart; f < layer.fillEnd; f++) {
      final before = counts.length;
      final end = i + source.fillCounts[f];
      for (; i < end; i++) {
        final start = starts[i], n = source.counts[i];
        if (clip != null) {
          final box = ui.Rect.fromLTRB(boxes[i * 4], boxes[i * 4 + 1], boxes[i * 4 + 2], boxes[i * 4 + 3]);
          if (box.right < clip.left || box.left > clip.right || box.bottom < clip.top || box.top > clip.bottom) {
            continue;
          }
          if (!(box.left >= clip.left && box.right <= clip.right && box.top >= clip.top && box.bottom <= clip.bottom)) {
            part.length = 0;
            for (var p = start; p < start + n; p++) {
              part.add(source.points[p * 2], source.points[p * 2 + 1]);
            }
            part.clip(0, clip);
            if (part.length < 6) continue;
            for (var p = 0; p < part.length; p += 2) {
              points
                ..add(part[p] - origin.dx)
                ..add(part[p + 1] - origin.dy);
            }
            counts.add(part.length ~/ 2);
            if (points.length > VelloInk.maxFloats) return null;
            continue;
          }
        }
        for (var p = start; p < start + n; p++) {
          points
            ..add(source.points[p * 2] - origin.dx)
            ..add(source.points[p * 2 + 1] - origin.dy);
        }
        counts.add(n);
        if (points.length > VelloInk.maxFloats) return null;
      }
      if (counts.length > before) {
        colors.add(source.colors[f]);
        fillCounts.add(counts.length - before);
      }
    }
    return VelloRequest(Float32List.fromList(points), Uint32List.fromList(counts), colors.firstOrNull ?? 0, scale,
        colors: Uint32List.fromList(colors), fillCounts: Uint32List.fromList(fillCounts));
  }

  void _trim([_Ink? owner, _Entry? added]) {
    final byteBudget = memory.inkLimit;
    while (_bytes > byteBudget || _entries > _maxEntries) {
      final pixels = _bytes > byteBudget;
      (_Ink, _Entry, int)? lowest;
      for (final ink in _inks.values) {
        for (final cells in ink.levels.values) {
          for (final entry in cells.values) {
            if (pixels && entry.bytes == 0) continue;
            final value = _ranks[entry.job] ?? 0;
            final best = lowest;
            if (best == null ||
                value < best.$3 ||
                (value == best.$3 && best.$2 == added) ||
                (value == best.$3 && entry != added && entry.used < best.$2.used)) {
              lowest = (ink, entry, value);
            }
          }
        }
      }
      if (lowest == null) return;
      final (ink, entry, _) = lowest;
      _evictions++;
      _remove(ink, entry.job.scale, entry.job.cell, entry);
      if (owner != null && entry == added) {
        if (_ranks.containsKey(entry.job)) {
          _insert(owner, _Entry.failed(retryAbove: pixels ? byteBudget : null)..job = entry.job);
        }
        return;
      }
    }
  }

  void _remove(_Ink ink, double level, _Cell cell, _Entry entry) {
    final cells = ink.levels[level]!;
    cells.remove(cell);
    if (cells.isEmpty) ink.levels.remove(level);
    entry.dispose();
    _bytes -= entry.bytes;
    _entries--;
  }

  void _drop(BigInt id) {
    final ink = _inks.remove(id);
    if (ink != null) _clearRasters(ink);
  }

  void _clearRasters(_Ink ink) {
    for (final cells in ink.levels.values) {
      for (final entry in cells.values) {
        entry.dispose();
        _bytes -= entry.bytes;
        _entries--;
      }
    }
    ink.levels.clear();
  }

  void _forgetHidden() {
    final hidden = [
      for (final MapEntry(:key, :value) in _inks.entries)
        if (!value.visible && !_floatingIds.contains(key)) (key, value),
    ];
    var dropped = false;
    for (final (id, ink) in hidden) {
      if (ink.levels.values.every((cells) => cells.values.every((e) => e.bytes == 0))) {
        _drop(id);
        dropped = true;
      }
    }
    final kept = [for (final (id, ink) in hidden) if (_inks.containsKey(id)) (id, ink)]
      ..sort((a, b) => b.$2.seen.compareTo(a.$2.seen));
    for (final (id, _) in kept.skip(_keptHidden)) {
      _drop(id);
      dropped = true;
    }
    if (dropped) onRetainedLost?.call();
  }

  void relieve() {
    if (_disposed) return;
    var dropped = false;
    for (final MapEntry(:key, :value) in _inks.entries.toList()) {
      if (!value.visible) {
        _drop(key);
        dropped = true;
      }
    }
    for (final ink in _inks.values) {
      for (final MapEntry(key: level, value: cells) in ink.levels.entries.toList()) {
        for (final MapEntry(key: cell, value: entry) in cells.entries.toList()) {
          if (entry.bytes > 0 && _ranks[entry.job] != _target) _remove(ink, level, cell, entry);
        }
      }
    }
    if (dropped) onRetainedLost?.call();
    _notify();
  }

  Future<void> _execute(_Job job) async {
    try {
      await _run(job);
    } finally {
      _making.remove(job);
      if (_disposed && _making.isEmpty) memory.leave(this);
    }
    if (_disposed) return;
    final entry = _fresh(job) ? (_inks[job.tile]?.levels[job.scale]?[job.cell]) : null;
    _finishJob(job, ready: entry != null && !entry.failed && entry.job == job);
  }

  void _finishJob(_Job job, {required bool ready}) {
    final wasWanted = _pendingWanted.remove(job);
    if (ready && wasWanted && (_screenImperfect || _stretched.contains(job.tile))) {
      _readyToRedraw = true;
    }
    if ((_moreWanted || _moreAhead) && _scheduler.waiting == 0) {
      _plan(finished: job);
    }
    if (!_readyToRedraw || _moreWanted) return;
    final done = _screenImperfect
        ? _pendingWanted.isEmpty
        : !_pendingWanted.any((pending) => _stretched.contains(pending.tile));
    if (!done) return;
    _readyToRedraw = false;
    _screenImperfect = false;
    _stretched.clear();
    _notify();
  }

  void _notify() {
    if (_notifying) return;
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      if (!_disposed) frames.changed(FrameReason.texture);
    });
  }

  void dispose() {
    _disposed = true;
    memory.inkNeed = 0;
    if (_making.isEmpty) memory.leave(this);
    onRetainedLost = null;
    _floatingIds = const {};
    _settle?.cancel();
    _scheduler.close();
    _pendingWanted.clear();
    _stretched.clear();
    _screenImperfect = _readyToRedraw = _moreWanted = _moreAhead = false;
    for (final id in _inks.keys.toList()) {
      _drop(id);
    }
    _visible = const [];
  }
}

class InkPoints {
  var _values = Float64List(1024);
  int length = 0;

  double operator [](int i) => _values[i];

  void add(double x, double y) {
    if (length + 2 > _values.length) _values = Float64List(_values.length * 2)..setRange(0, length, _values);
    _values[length++] = x;
    _values[length++] = y;
  }

  void addAxis(Float32List source, int first, int end, double a, double d, double tx, double ty, double ratio) {
    final needed = length + end - first;
    if (needed > _values.length) {
      _values = Float64List(1 << (needed - 1).bitLength)..setRange(0, length, _values);
    }
    final target = _values;
    var at = length;
    for (var i = first; i < end; i += 2) {
      target[at++] = (a * source[i] + tx) * ratio;
      target[at++] = (d * source[i + 1] + ty) * ratio;
    }
    length = at;
  }

  void clip(int start, ui.Rect rect) {
    for (final (axis, limit, sign) in [(0, rect.left, 1), (0, rect.right, -1), (1, rect.top, 1), (1, rect.bottom, -1)]) {
      final end = length;
      if (end == start) return;
      var px = _values[end - 2], py = _values[end - 1];
      var before = ((axis == 0 ? px : py) - limit) * sign >= 0;
      for (var i = start; i < end; i += 2) {
        final x = _values[i], y = _values[i + 1];
        final now = ((axis == 0 ? x : y) - limit) * sign >= 0;
        if (now != before) {
          axis == 0 ? add(limit, py + (y - py) * (limit - px) / (x - px)) : add(px + (x - px) * (limit - py) / (y - py), limit);
        }
        if (now) add(x, y);
        px = x;
        py = y;
        before = now;
      }
      _values.setRange(start, start + length - end, _values, end);
      length = start + length - end;
    }
  }
}
