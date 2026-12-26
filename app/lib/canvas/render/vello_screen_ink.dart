import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../src/rust/api.dart' show velloScreenRuns;
import 'vello_tiles.dart' show InkPoints, VelloInk;

typedef InkPlacement = ({double a, double b, double c, double d, double x, double y});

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
  double _left = double.infinity;
  double _top = double.infinity;
  double _right = double.negativeInfinity;
  double _bottom = double.negativeInfinity;
  int _pixels = 0;
  int _runs = 0;
  bool rendered = false;

  void add(ui.Canvas canvas, VelloInk ink, InkPlacement placement, {List<(ui.Path, ui.Paint)>? marks}) {
    final (a: a, b: b, c: c, d: d, x: tx, y: ty) = placement;
    var mark = 0;
    for (final layer in ink.layers) {
      final blend = layer.blend;
      if (blend != ui.BlendMode.srcOver) {
        flush(canvas);
        if (marks != null) {
          while (mark < marks.length && marks[mark].$2.blendMode == ui.BlendMode.srcOver) {
            mark++;
          }
          final (path, paint) = marks[mark++];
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
      final offsets = ink.contourOffsets;
      double xAt(int i) => (a * ink.points[i] + c * ink.points[i + 1] + tx) * ratio;
      double yAt(int i) => (b * ink.points[i] + d * ink.points[i + 1] + ty) * ratio;
      var contour = layer.contourStart;
      final box = ink.contourBounds;
      bool misses(int n) {
        final left = box[n * 4], top = box[n * 4 + 1], right = box[n * 4 + 2], bottom = box[n * 4 + 3];
        final cx = (left + right) / 2, cy = (top + bottom) / 2, hx = (right - left) / 2, hy = (bottom - top) / 2;
        final x = (a * cx + c * cy + tx) * ratio, y = (b * cx + d * cy + ty) * ratio;
        final reachX = (a.abs() * hx + c.abs() * hy) * ratio + 2, reachY = (b.abs() * hx + d.abs() * hy) * ratio + 2;
        return x + reachX < _region.left || x - reachX > _region.right ||
            y + reachY < _region.top || y - reachY > _region.bottom;
      }

      for (var f = layer.fillStart; f < layer.fillEnd; f++) {
        final endContour = contour + ink.fillCounts[f];
        final startCount = _counts.length;
        for (; contour < endContour; contour++) {
          if (misses(contour)) continue;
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
          if (right < _region.left - 1 || bottom < _region.top - 1 ||
              left > _region.right + 1 || top > _region.bottom + 1) {
            _points.length = start;
            continue;
          }
          if (left >= _region.left && top >= _region.top && right <= _region.right && bottom <= _region.bottom) {
            _counts.add((end - first) ~/ 2);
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
      final left = box.left.floor(), top = box.top.floor();
      final width = box.right.ceil() - left, height = box.bottom.ceil() - top;
      _pixels += width * height;
      if (_pixels > maxPixels) throw const ScreenInkBudgetExceeded();
      final values = Float64List(_words.length * 2);
      for (var i = 0; i < values.length; i += 6) {
        values[i] = 1;
        values[i + 3] = 1;
      }
      final words = Uint32List.fromList(_words);
      final counts = Uint32List.fromList(_counts);
      for (var y = 0; y < height; y += 1024) {
        for (var x = 0; x < width; x += 1024) {
          final points = Float32List(_points.length);
          for (var i = 0; i < points.length; i += 2) {
            points[i] = _points[i] - (left + x);
            points[i + 1] = _points[i + 1] - (top + y);
          }
          final runs = velloScreenRuns(
            width: math.min(1024, width - x),
            height: math.min(1024, height - y),
            words: words,
            values: values,
            points: points,
            counts: counts,
          );
          if (runs == null) throw const ScreenInkBudgetExceeded();
          _runs += runs.length ~/ 4;
          if (_runs > maxRuns) throw const ScreenInkBudgetExceeded();
          if (runs.isNotEmpty) rendered = true;
          drawRuns(canvas, runs, left + x, top + y, blend, ratio);
        }
      }
    }
    _words.clear();
    _points.length = 0;
    _counts.clear();
    _left = _top = double.infinity;
    _right = _bottom = double.negativeInfinity;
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
