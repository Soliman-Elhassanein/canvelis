import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../src/rust/api.dart' show velloScreenRuns;
import 'picture_memory.dart';
import 'vello_tiles.dart' show InkPoints, VelloInk;

typedef InkPlacement = ({double a, double b, double c, double d, double x, double y});

typedef InkCost = ({int pixels, int runs});

class ScreenInkBudgetExceeded implements Exception {
  const ScreenInkBudgetExceeded();
}

class FloatingRuns implements PictureHolder {
  FloatingRuns(this.memory);

  final PictureMemory memory;
  ({int width, int height, Uint32List words, Uint32List values, Uint32List points, Uint32List counts, Uint32List runs})? _last;

  @override
  int bytes = 0;

  @override
  void letGo(Kept rank, int bytes) => clear();

  void clear() {
    _last = null;
    bytes = 0;
  }

  static bool _equal(Uint32List a, Uint32List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Uint32List? _raster(int width, int height, List<int> commands, Float64List transforms,
      Float32List coordinates, Uint32List counts) {
    final words = Uint32List.fromList(commands);
    final values = Uint32List.sublistView(transforms);
    final points = Uint32List.sublistView(coordinates);
    final last = _last;
    if (last != null && last.width == width && last.height == height &&
        _equal(last.words, words) && _equal(last.values, values) &&
        _equal(last.counts, counts) && _equal(last.points, points)) {
      return last.runs;
    }
    clear();
    final runs = velloScreenRuns(
      width: width,
      height: height,
      words: words.asUnmodifiableView(),
      values: transforms,
      points: coordinates.asUnmodifiableView(),
      counts: counts.asUnmodifiableView(),
    );
    if (runs == null || runs.isEmpty) return runs;
    final size = 2 * Uint16List.bytesPerElement + words.lengthInBytes + values.lengthInBytes +
        points.lengthInBytes + counts.lengthInBytes + runs.lengthInBytes;
    if (memory.room(size, Kept.spare)) {
      _last = (
        width: width,
        height: height,
        words: words.asUnmodifiableView(),
        values: Uint32List.fromList(values).asUnmodifiableView(),
        points: points.asUnmodifiableView(),
        counts: counts.asUnmodifiableView(),
        runs: Uint32List.fromList(runs).asUnmodifiableView(),
      );
      bytes = size;
    }
    return runs;
  }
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
  int _vertexBytes = 0;
  int get vertexBytes => _vertexBytes;
  bool rendered = false;
  int committedAxisBatches = 0;
  FloatingRuns? floatingRuns;

  InkCost get usage => (pixels: _pixels, runs: _runs);

  void chargeReplay(InkCost cost) {
    _pixels += cost.pixels;
    _runs += cost.runs;
    if (_pixels > maxPixels || _runs > maxRuns) throw const ScreenInkBudgetExceeded();
    if (cost.runs > 0) rendered = true;
  }

  void _drawBatch(ui.Canvas canvas, Uint32List? runs, int x, int y, ui.BlendMode blend,
      void Function(Uint32List runs, int x, int y)? drawLive) {
    if (runs == null) throw const ScreenInkBudgetExceeded();
    _runs += runs.length ~/ 4;
    if (_runs > maxRuns) throw const ScreenInkBudgetExceeded();
    if (runs.isNotEmpty) rendered = true;
    if (drawLive != null) {
      drawLive(runs, x, y);
      return;
    }
    final quads = drawRuns(canvas, runs, x, y, blend, ratio).quads;
    const dlVertexBytes = 8 + 20;
    const quadBytes = 4 * dlVertexBytes + 6 * Uint16List.bytesPerElement;
    const dlVerticesHeader = 64;
    _vertexBytes += quads * quadBytes + ((quads + _batch - 1) ~/ _batch) * dlVerticesHeader;
  }

  bool tryDrawAxisSelection(ui.Canvas canvas, List<(VelloInk, InkPlacement)> pieces) {
    if (pieces.isEmpty || _points.length != 0 || !ratio.isFinite || ratio <= 0) return false;
    var contours = 0, coordinates = 0, fills = 0;
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (final (ink, pose) in pieces) {
      if (pose.b != 0 || pose.c != 0 || ink.layers.length != 1 ||
          ink.layers.first.blend != ui.BlendMode.srcOver) {
        return false;
      }
      contours += ink.counts.length;
      coordinates += ink.points.length;
      fills += ink.fillCounts.length;
      if (contours > 1 << 18 || coordinates > 1 << 24) return false;
      final box = ink.pointBounds;
      if (!box.isFinite) return false;
      final x0 = (pose.a * box.left + pose.x) * ratio, x1 = (pose.a * box.right + pose.x) * ratio;
      final y0 = (pose.d * box.top + pose.y) * ratio, y1 = (pose.d * box.bottom + pose.y) * ratio;
      left = math.min(left, math.min(x0, x1));
      right = math.max(right, math.max(x0, x1));
      top = math.min(top, math.min(y0, y1));
      bottom = math.max(bottom, math.max(y0, y1));
    }
    if (!(left >= _region.left && top >= _region.top && right <= _region.right && bottom <= _region.bottom)) {
      return false;
    }
    final rect = ui.Rect.fromLTRB(left, top, right, bottom).inflate(1).intersect(_region);
    if (!rect.isFinite || rect.isEmpty) return false;
    final x = rect.left.floor(), y = rect.top.floor();
    final width = rect.right.ceil() - x, height = rect.bottom.ceil() - y;
    if (width > 1024 || height > 1024 || _pixels + width * height > maxPixels) return false;
    final points = Float32List(coordinates);
    final counts = Uint32List(contours);
    final words = Uint32List(fills * 3);
    final values = Float64List(fills * 6);
    var point = 0, contour = 0, fill = 0;
    for (final (ink, pose) in pieces) {
      final source = ink.points;
      for (var i = 0; i < source.length; i += 2) {
        points[point++] = (pose.a * source[i] + pose.x) * ratio - x;
        points[point++] = (pose.d * source[i + 1] + pose.y) * ratio - y;
      }
      counts.setRange(contour, contour + ink.counts.length, ink.counts);
      contour += ink.counts.length;
      for (var f = 0; f < ink.fillCounts.length; f++, fill++) {
        words[fill * 3 + 1] = ink.colors[f];
        words[fill * 3 + 2] = ink.fillCounts[f];
        values[fill * 6] = 1;
        values[fill * 6 + 3] = 1;
      }
    }
    _pixels += width * height;
    final cache = floatingRuns;
    final runs = cache == null
        ? velloScreenRuns(width: width, height: height, words: words, values: values, points: points, counts: counts)
        : cache._raster(width, height, words, values, points, counts);
    _drawBatch(canvas, runs, x, y, ui.BlendMode.srcOver, null);
    return true;
  }

  bool tryDrawSelection(ui.Canvas canvas, List<(VelloInk, InkPlacement)> pieces) {
    if (pieces.isEmpty || _points.length != 0) return false;
    var contours = 0, coordinates = 0;
    for (final (ink, _) in pieces) {
      if (ink.layers.length != 1 || ink.layers.first.blend != ui.BlendMode.srcOver) return false;
      contours += ink.counts.length;
      coordinates += ink.points.length;
    }
    if (contours > 1 << 18 || coordinates > 1 << 24) return false;
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (final (ink, placement) in pieces) {
      final (a: a, b: b, c: c, d: d, x: tx, y: ty) = placement;
      final points = ink.points;
      for (var i = 0; i < points.length; i += 2) {
        final x = (a * points[i] + c * points[i + 1] + tx) * ratio;
        final y = (b * points[i] + d * points[i + 1] + ty) * ratio;
        _points.add(x, y);
        left = math.min(left, x);
        top = math.min(top, y);
        right = math.max(right, x);
        bottom = math.max(bottom, y);
      }
      if (!(left >= _region.left && top >= _region.top && right <= _region.right && bottom <= _region.bottom) ||
          right.ceil() - left.floor() > 1022 || bottom.ceil() - top.floor() > 1022) {
        _points.length = 0;
        return false;
      }
    }
    _left = left;
    _top = top;
    _right = right;
    _bottom = bottom;
    for (final (ink, _) in pieces) {
      _counts.addAll(ink.counts);
      for (var f = 0; f < ink.fillCounts.length; f++) {
        _words.add(0);
        _words.add(ink.colors[f]);
        _words.add(ink.fillCounts[f]);
      }
    }
    flush(canvas);
    return true;
  }

  @visibleForTesting
  int get debugVisitedContours => _visitedContours;

  @visibleForTesting
  int get debugFlushes => _flushes;

  void add(ui.Canvas canvas, VelloInk ink, InkPlacement placement, {List<(ui.Path, ui.Paint)>? marks}) {
    final (a: a, b: b, c: c, d: d, x: tx, y: ty) = placement;
    final points = ink.points;
    final box = ink.contourBounds;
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
      return missesBox(box, contour);
    }

    const bulkContours = bool.fromEnvironment('CANVELIS_BULK_CONTOURS', defaultValue: true);
    final axis = bulkContours && b == 0 && c == 0 && ratio.isFinite && ratio > 0;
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
          var inside = false;
          if (axis && box[contour * 4].isFinite && box[contour * 4 + 1].isFinite &&
              box[contour * 4 + 2].isFinite && box[contour * 4 + 3].isFinite) {
            final k = contour * 4;
            left = (a * box[a < 0 ? k + 2 : k] + tx) * ratio;
            right = (a * box[a < 0 ? k : k + 2] + tx) * ratio;
            top = (d * box[d < 0 ? k + 3 : k + 1] + ty) * ratio;
            bottom = (d * box[d < 0 ? k + 1 : k + 3] + ty) * ratio;
            inside = left >= _region.left && top >= _region.top && right <= _region.right && bottom <= _region.bottom;
          }
          if (inside) {
            _points.addAxis(ink.points, first, end, a, d, tx, ty, ratio);
          } else {
            left = top = double.infinity;
            right = bottom = double.negativeInfinity;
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
            inside = left >= _region.left && top >= _region.top && right <= _region.right && bottom <= _region.bottom;
          }
          if (inside) {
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

  void flush(ui.Canvas canvas, {ui.BlendMode blend = ui.BlendMode.srcOver,
      void Function(Uint32List runs, int x, int y)? drawLive}) {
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
        _drawBatch(canvas, runs, x, y, blend,
            blend == ui.BlendMode.srcOver && width <= 1024 && height <= 1024 ? drawLive : null);
      }, floatingRuns: floatingRuns);
    }
    _bounds.clear();
    _words.clear();
    _points.length = 0;
    _counts.clear();
    _left = _top = double.infinity;
    _right = _bottom = double.negativeInfinity;
  }

  static bool _packAllCounts(List<int> commands, List<int> lengths, Uint32List counts, int coordinates) {
    var contours = 0;
    for (var i = 2; i < commands.length; i += 3) {
      final count = commands[i];
      if (count <= 0) return false;
      contours += count;
    }
    if (contours != lengths.length) return false;
    var points = 0;
    for (var i = 0; i < contours; i++) {
      final length = lengths[i];
      counts[i] = length;
      points += length;
    }
    return points * 2 == coordinates;
  }

  static void rasterTiles(int left, int top, int width, int height, List<int> commands, Float64List transforms,
      InkPoints source, List<int> lengths, List<ui.Rect> bounds, void Function(Uint32List?, int, int) draw,
      {FloatingRuns? floatingRuns}) {
    if (commands.isEmpty || width <= 0 || height <= 0) return;
    final operations = commands.length ~/ 3;
    final stride = transforms.length ~/ operations;
    final points = Float32List(source.length);
    final counts = Uint32List(lengths.length);
    if (width <= 1024 && height <= 1024 && transforms.length == stride * operations &&
        _packAllCounts(commands, lengths, counts, points.length)) {
      for (var i = 0; i < points.length; i += 2) {
        points[i] = source[i] - left;
        points[i + 1] = source[i + 1] - top;
      }
      if (floatingRuns != null) {
        draw(floatingRuns._raster(width, height, commands, transforms, points, counts), left, top);
        return;
      }
      final runs = velloScreenRuns(
        width: width,
        height: height,
        words: commands,
        values: transforms,
        points: points,
        counts: counts,
      );
      draw(runs, left, top);
      return;
    }
    floatingRuns?.clear();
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

  static ({int quads, int scratchBytes}) drawRuns(
      ui.Canvas canvas, Uint32List runs, int x, int y, ui.BlendMode blend, double ratio) {
    final count = runs.length ~/ 4;
    if (count == 0) return (quads: 0, scratchBytes: 0);
    var solid = count > 1 && runs[(count - 1) * 4 + 2] == runs[2] + count - 1;
    if (solid) {
      for (var i = 1; i < count; i++) {
        final at = i * 4;
        if (runs[at] != runs[0] || runs[at + 1] != runs[1] ||
            runs[at + 2] != runs[2] + i || runs[at + 3] != runs[3]) {
          solid = false;
          break;
        }
      }
    }
    final quads = solid ? 1 : count;
    final height = solid ? count : 1;
    final capacity = math.min(_batch, quads);
    final positions = Float32List(capacity * 8);
    final colors = Int32List(capacity * 4);
    final paint = ui.Paint()
      ..blendMode = blend
      ..isAntiAlias = false;
    canvas.save();
    canvas.scale(1 / ratio);
    canvas.translate(x.toDouble(), y.toDouble());
    for (var first = 0; first < quads; first += _batch) {
      final n = math.min(_batch, quads - first);
      for (var i = 0; i < n; i++) {
        final at = (first + i) * 4;
        final left = runs[at].toDouble(), right = runs[at + 1].toDouble(), top = runs[at + 2].toDouble();
        final p = i * 8, v = i * 4, color = runs[at + 3];
        positions[p] = positions[p + 6] = left;
        positions[p + 2] = positions[p + 4] = right;
        positions[p + 1] = positions[p + 3] = top;
        positions[p + 5] = positions[p + 7] = top + height;
        colors[v] = colors[v + 1] = colors[v + 2] = colors[v + 3] = color;
      }
      final indices = Uint16List.sublistView(_quads, 0, n * 6);
      final vertices = ui.Vertices.raw(
        ui.VertexMode.triangles,
        n == capacity ? positions : Float32List.sublistView(positions, 0, n * 8),
        colors: n == capacity ? colors : Int32List.sublistView(colors, 0, n * 4),
        indices: indices,
      );
      canvas.drawVertices(vertices, ui.BlendMode.dst, paint);
      vertices.dispose();
    }
    canvas.restore();
    return (quads: quads, scratchBytes: positions.lengthInBytes + colors.lengthInBytes);
  }
}
