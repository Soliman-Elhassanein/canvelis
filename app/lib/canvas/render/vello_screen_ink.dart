import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../src/rust/api.dart' show velloScreenRuns;
import 'vello_tiles.dart' show InkPoints, VelloInk;

typedef InkPlacement = ({double a, double b, double c, double d, double x, double y});

typedef InkCost = ({int pixels, int runs});

class ScreenInkBudgetExceeded implements Exception {
  const ScreenInkBudgetExceeded();
}

class ScreenInk {
  ScreenInk(this.viewport, this.ratio, {this.maxPixels = 1 << 21, this.maxRuns = 1 << 20, ui.Rect? region})
      : _region = region ?? ui.Rect.fromLTWH(0, 0, viewport.width * ratio, viewport.height * ratio);

  final ui.Size viewport;
  final double ratio;
  final int maxPixels;
  final int maxRuns;
  final ui.Rect _region;
  final _words = <int>[];
  final _points = InkPoints();
  final _counts = <int>[];
  final _bounds = <ui.Rect>[];
  double _left = double.infinity;
  double _top = double.infinity;
  double _right = double.negativeInfinity;
  double _bottom = double.negativeInfinity;
  int _pixels = 0;
  int _runs = 0;
  int _visitedContours = 0;
  int _flushes = 0;
  bool rendered = false;

  @visibleForTesting
  int get debugVisitedContours => _visitedContours;

  @visibleForTesting
  int get debugFlushes => _flushes;

  InkCost get cost => (pixels: _pixels, runs: _runs);

  void charge(InkCost replayed) {
    _pixels += replayed.pixels;
    _runs += replayed.runs;
    if (_pixels > maxPixels || _runs > maxRuns) throw const ScreenInkBudgetExceeded();
    if (replayed.runs > 0) rendered = true;
  }

  void add(ui.Canvas canvas, VelloInk ink, InkPlacement placement, {List<(ui.Path, ui.Paint)>? marks}) {
    final (a: a, b: b, c: c, d: d, x: tx, y: ty) = placement;
    final points = ink.points;
    final contourBounds = ink.contourBounds;
    final regionLeft = _region.left, regionTop = _region.top;
    final regionRight = _region.right, regionBottom = _region.bottom;
    final tileBounds = _region.width > 1023 || _region.height > 1023;
    double xAt(int i) => (a * points[i] + c * points[i + 1] + tx) * ratio;
    double yAt(int i) => (b * points[i] + d * points[i + 1] + ty) * ratio;
    bool missesBox(Float32List box, int n) {
      final left = box[n * 4], top = box[n * 4 + 1], right = box[n * 4 + 2], bottom = box[n * 4 + 3];
      final cx = (left + right) / 2, cy = (top + bottom) / 2, hx = (right - left) / 2, hy = (bottom - top) / 2;
      final x = (a * cx + c * cy + tx) * ratio, y = (b * cx + d * cy + ty) * ratio;
      final reachX = (a.abs() * hx + c.abs() * hy) * ratio + 2, reachY = (b.abs() * hx + d.abs() * hy) * ratio + 2;
      if (!x.isFinite || !y.isFinite || !reachX.isFinite || !reachY.isFinite) {
        throw const ScreenInkBudgetExceeded();
      }
      return x + reachX < regionLeft || x - reachX > regionRight ||
          y + reachY < regionTop || y - reachY > regionBottom;
    }

    bool missesContour(int contour) {
      _visitedContours++;
      return missesBox(contourBounds, contour);
    }

    var mark = 0;
    final offsets = ink.contourOffsets;
    for (var l = 0; l < ink.layers.length; l++) {
      final layer = ink.layers[l];
      final blend = layer.blend;
      final count = layer.contourEnd - layer.contourStart;
      final hidden = count <= 0 || (count > 1 && missesBox(ink.layerBounds, l));
      if (blend != ui.BlendMode.srcOver) {
        flush(canvas);
        if (marks != null) {
          while (mark < marks.length && marks[mark].$2.blendMode == ui.BlendMode.srcOver) {
            mark++;
          }
          final (path, paint) = marks[mark++];
          if (hidden) continue;
          var first = layer.contourStart;
          while (first < layer.contourEnd && missesContour(first)) {
            first++;
          }
          if (first == layer.contourEnd) continue;
          canvas.save();
          if (b == 0 && c == 0) {
            canvas.translate(tx, ty);
            canvas.scale(a, d);
          } else {
            canvas.transform(Float64List.fromList([a, b, 0, 0, c, d, 0, 0, 0, 0, 1, 0, tx, ty, 0, 1]));
          }
          canvas.drawPath(path, paint);
          canvas.restore();
          continue;
        }
      }
      if (hidden) continue;
      var contour = layer.contourStart;
      for (var f = layer.fillStart; f < layer.fillEnd; f++) {
        final endContour = contour + ink.fillCounts[f];
        final startCount = _counts.length;
        for (; contour < endContour; contour++) {
          if (missesContour(contour)) continue;
          final first = offsets[contour], end = offsets[contour + 1], start = _points.length;
          if (start + end - first > 1 << 24) {
            throw const ScreenInkBudgetExceeded();
          }
          var left = double.infinity, top = double.infinity;
          var right = double.negativeInfinity, bottom = double.negativeInfinity;
          for (var i = first; i < end; i += 2) {
            final x = xAt(i), y = yAt(i);
            _points.add(x, y);
            left = math.min(left, x);
            top = math.min(top, y);
            right = math.max(right, x);
            bottom = math.max(bottom, y);
          }
          if (right < regionLeft - 1 || bottom < regionTop - 1 ||
              left > regionRight + 1 || top > regionBottom + 1) {
            _points.length = start;
            continue;
          }
          if (left >= regionLeft && top >= regionTop && right <= regionRight && bottom <= regionBottom) {
            _counts.add((end - first) ~/ 2);
            if (tileBounds) _bounds.add(ui.Rect.fromLTRB(left, top, right, bottom));
            _left = math.min(_left, left);
            _top = math.min(_top, top);
            _right = math.max(_right, right);
            _bottom = math.max(_bottom, bottom);
            continue;
          }
          _points.clip(start, _region);
          if (_points.length - start < 6) {
            _points.length = start;
            continue;
          }
          for (var i = start; i < _points.length; i += 2) {
            _left = math.min(_left, _points[i]);
            _top = math.min(_top, _points[i + 1]);
            _right = math.max(_right, _points[i]);
            _bottom = math.max(_bottom, _points[i + 1]);
          }
          _counts.add((_points.length - start) ~/ 2);
          if (tileBounds) _bounds.add(ui.Rect.fromLTRB(left, top, right, bottom));
        }
        if (_counts.length != startCount) {
          _words.addAll([0, ink.colors[f], _counts.length - startCount]);
        }
        if (blend == ui.BlendMode.srcOver && _counts.length > 1 << 18) flush(canvas);
      }
      if (blend != ui.BlendMode.srcOver) flush(canvas, blend: blend);
    }
  }

  void flush(ui.Canvas canvas, {ui.BlendMode blend = ui.BlendMode.srcOver}) {
    if (_points.length == 0) return;
    final rect = ui.Rect.fromLTRB(_left, _top, _right, _bottom).inflate(1);
    if (!rect.isFinite) throw const ScreenInkBudgetExceeded();
    final box = rect.intersect(_region);
    if (!box.isEmpty) {
      _flushes++;
      final left = box.left.floor(), top = box.top.floor();
      final width = box.right.ceil() - left, height = box.bottom.ceil() - top;
      _pixels += width * height;
      if (_pixels > maxPixels) throw const ScreenInkBudgetExceeded();
      final values = Float64List(_words.length * 2);
      for (var i = 0; i < values.length; i += 6) {
        values[i] = 1;
        values[i + 3] = 1;
      }
      rasterTiles(left, top, width, height, _words, values, _points, _counts, _bounds, (runs, x, y) {
        if (runs == null) throw const ScreenInkBudgetExceeded();
        _runs += runs.length ~/ 4;
        if (_runs > maxRuns) throw const ScreenInkBudgetExceeded();
        if (runs.isNotEmpty) rendered = true;
        drawRuns(canvas, runs, x, y, blend, ratio);
      });
    }
    _bounds.clear();
    _words.clear();
    _points.length = 0;
    _counts.clear();
    _left = _top = double.infinity;
    _right = _bottom = double.negativeInfinity;
  }

  static void rasterTiles(int left, int top, int width, int height, List<int> commands, Float64List transforms,
      InkPoints source, List<int> lengths, List<ui.Rect> bounds, void Function(Uint32List?, int, int) draw) {
    final stride = transforms.length ~/ (commands.length ~/ 3);
    final points = Float32List(source.length);
    final counts = Uint32List(lengths.length);
    final words = Uint32List(commands.length);
    final values = Float64List(transforms.length);
    for (var y = top; y < top + height; y += 1024) {
      for (var x = left; x < left + width; x += 1024) {
        final w = math.min(1024, left + width - x), h = math.min(1024, top + height - y);
        final tile = width <= 1024 && height <= 1024
            ? null
            : ui.Rect.fromLTRB(x - 1.0, y - 1.0, x + w + 1.0, y + h + 1.0);
        var point = 0, contour = 0, used = 0, kept = 0, word = 0, value = 0;
        for (var op = 0; op < commands.length; op += 3) {
          final first = kept, end = contour + commands[op + 2];
          for (; contour < end; contour++) {
            final count = lengths[contour];
            if (tile != null && !tile.overlaps(bounds[contour])) {
              point += 2 * count;
              continue;
            }
            counts[kept++] = count;
            final last = point + 2 * count;
            while (point < last) {
              points[used++] = source[point++] - x;
              points[used++] = source[point++] - y;
            }
          }
          if (first == kept) continue;
          words[word++] = commands[op];
          words[word++] = commands[op + 1];
          words[word++] = kept - first;
          values.setRange(value, value + stride, transforms, op ~/ 3 * stride);
          value += stride;
        }
        if (kept == 0) continue;
        final runs = velloScreenRuns(
          width: w,
          height: h,
          words: Uint32List.sublistView(words, 0, word),
          values: Float64List.sublistView(values, 0, value),
          points: Float32List.sublistView(points, 0, used),
          counts: Uint32List.sublistView(counts, 0, kept),
        );
        draw(runs, x, y);
      }
    }
  }

  static const _batch = 4096;
  static final _quads = Uint16List.fromList([
    for (var v = 0; v < _batch * 4; v += 4) ...[v, v + 1, v + 2, v, v + 2, v + 3],
  ]);

  static void drawRuns(ui.Canvas canvas, Uint32List runs, int x, int y, ui.BlendMode blend, double ratio) {
    if (runs.isEmpty) return;
    final paint = ui.Paint()
      ..blendMode = blend
      ..isAntiAlias = false;
    canvas.save();
    canvas.scale(1 / ratio);
    canvas.translate(x.toDouble(), y.toDouble());
    for (var first = 0; first < runs.length; first += _batch * 4) {
      final n = math.min(_batch, (runs.length - first) ~/ 4);
      final positions = Float32List(n * 8);
      final colors = Int32List(n * 4);
      for (var i = 0; i < n; i++) {
        final at = first + i * 4;
        final left = runs[at].toDouble(), right = runs[at + 1].toDouble(), top = runs[at + 2].toDouble();
        final p = i * 8, v = i * 4, color = runs[at + 3];
        positions[p] = positions[p + 6] = left;
        positions[p + 2] = positions[p + 4] = right;
        positions[p + 1] = positions[p + 3] = top;
        positions[p + 5] = positions[p + 7] = top + 1;
        colors[v] = colors[v + 1] = colors[v + 2] = colors[v + 3] = color;
      }
      final indices = Uint16List.sublistView(_quads, 0, n * 6);
      final vertices = ui.Vertices.raw(ui.VertexMode.triangles, positions, colors: colors, indices: indices);
      canvas.drawVertices(vertices, ui.BlendMode.dst, paint);
      vertices.dispose();
    }
    canvas.restore();
  }
}
