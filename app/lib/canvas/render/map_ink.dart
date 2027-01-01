import 'dart:math' as math;
import 'dart:ui';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show MapDashData, MapInkData;
import 'highlighter.dart' show inkPaint;
import 'text_box.dart' show TextShape;

typedef _Sample = (Offset, double);

({TextShape? fill, Iterable<TextShape> strokes, BlendMode blend}) mapInkShapes(
  MapInkData ink,
  Offset origin, {
  HighlighterOverlap overlap = HighlighterOverlap.blend,
}) {
  late final path = _samples(ink, origin);
  final (color, blend) = inkPaint(ink.color, highlighter: ink.highlighter, darkPaper: false, overlap: overlap);
  final TextShape? fill = ink.fillOpacity > 0 && path.samples.length > 2
      ? (
          box: null,
          line: [for (final p in path.samples) p.$1],
          color: Color(ink.color).withValues(alpha: ink.fillOpacity / 100),
          stroke: 0.0,
        )
      : null;
  Iterable<TextShape> strokes() sync* {
    if (path.samples.isEmpty) return;
    yield* _strokes(_runs(path.samples, ink.dash, path.tip), Color(color));
  }

  return (fill: fill, strokes: strokes(), blend: blend);
}

({List<_Sample> samples, _Sample? tip}) _samples(MapInkData ink, Offset origin) {
  final points = ink.points;
  final knots = <_Sample>[];
  _Sample? tip;
  for (var i = 0; i + 2 < points.length; i += 3) {
    final sample = (origin + Offset(points[i], points[i + 1]), points[i + 2]);
    if (ink.dash?.solidFrom == i ~/ 3) tip = sample;
    if (knots.isNotEmpty && knots.last.$1 == sample.$1) knots.removeLast();
    knots.add(sample);
  }
  final samples = ink.dash?.fitted == true || knots.length < 3 ? knots : _curve(knots);
  return (samples: samples, tip: tip);
}

Iterable<TextShape> _strokes(Iterable<List<_Sample>> runs, Color paint) sync* {
  for (final run in runs) {
    final width = run.first.$2;
    if (run.length == 1) {
      final radius = width / 2;
      final dot = RRect.fromRectAndRadius(Rect.fromCircle(center: run.first.$1, radius: radius), Radius.circular(radius));
      yield (box: dot, line: const [], color: paint, stroke: 0);
    } else if (run.every((p) => p.$2 == width)) {
      yield (box: null, line: [for (final p in run) p.$1], color: paint, stroke: width);
    } else {
      yield (box: null, line: _outline(run), color: paint, stroke: 0);
    }
  }
}

List<Offset> _outline(List<_Sample> run) {
  final outline = <Offset>[];
  void edge(int start, int end, int step) {
    Offset? previous;
    for (var i = start; i != end; i += step) {
      final (point, width) = run[i];
      final delta = run[i + step].$1 - point;
      if (delta == Offset.zero) continue;
      final normal = Offset(delta.dy, -delta.dx) / delta.distance;
      if (previous != null && previous != normal) {
        final turn = math.atan2(
          previous.dx * normal.dy - previous.dy * normal.dx,
          previous.dx * normal.dx + previous.dy * normal.dy,
        );
        outline.add(point + previous * (width / 2));
        if (turn > 0 || turn == -math.pi) {
          _arc(outline, point, width / 2, previous.direction, turn.abs());
        }
      }
      outline.add(point + normal * (width / 2));
      previous = normal;
    }
    if (previous == null) return;
    final (point, width) = run[end];
    outline.add(point + previous * (width / 2));
    _arc(outline, point, width / 2, previous.direction, math.pi);
  }

  edge(0, run.length - 1, 1);
  edge(run.length - 1, 0, -1);
  return outline;
}

void _arc(List<Offset> outline, Offset center, double radius, double start, double turn) {
  final steps = (9 * turn / math.pi).ceil();
  for (var i = 1; i < steps; i++) {
    outline.add(center + Offset.fromDirection(start + turn * i / steps, radius));
  }
}

List<_Sample> _curve(List<_Sample> knots) {
  final line = <_Sample>[knots.first];
  double turn(int index) {
    if (index == 0 || index == knots.length - 1) return 0;
    final a = knots[index].$1 - knots[index - 1].$1;
    final b = knots[index + 1].$1 - knots[index].$1;
    final angle = math.atan2(a.dx * b.dy - a.dy * b.dx, a.dx * b.dx + a.dy * b.dy).abs();
    return angle + 1e-5 >= 75 * math.pi / 180 ? 0 : angle;
  }

  var budget = 200000;
  var before = 0.0;
  for (var i = 1; i < knots.length; i++) {
    final after = turn(i);
    final (a, wa) = knots[i - 1];
    final (b, wb) = knots[i];
    final delta = b - a;
    if (budget > 0 && before + after > 0 && delta.distance > 1e-6) {
      final p = before == 0 ? a - delta : knots[i - 2].$1;
      final q = after == 0 ? b + delta : knots[i + 1].$1;
      final start = math.sqrt((a - p).distance);
      final span = math.sqrt(delta.distance);
      final end = start + span;
      final last = end + math.sqrt((q - b).distance);
      Offset at(double t) {
        final u = start + t * span;
        final left = Offset.lerp(p, a, u / start)!;
        final middle = Offset.lerp(a, b, t)!;
        final right = Offset.lerp(b, q, (u - end) / (last - end))!;
        return Offset.lerp(Offset.lerp(left, middle, u / end), Offset.lerp(middle, right, (u - start) / (last - start)), t)!;
      }

      var bend = 0.0;
      for (final t in const [0.25, 0.5, 0.75]) {
        final d = at(t) - a;
        bend = math.max(bend, (d.dx * delta.dy - d.dy * delta.dx).abs() / delta.distance);
      }
      final limit = math.min(math.min(24, budget + 1), (math.max(before, after) * 90 / math.pi).ceil());
      final pieces = math.min(limit, math.sqrt(bend / (0.02 * math.max(1e-6, (wa + wb) / 2))).ceil());
      for (var j = 1; j < pieces; j++) {
        final t = j / pieces;
        line.add((at(t), wa + (wb - wa) * t));
        budget--;
      }
    }
    line.add(knots[i]);
    before = after;
  }
  return line;
}

Iterable<List<_Sample>> _runs(List<_Sample> points, MapDashData? dash, _Sample? tip) sync* {
  if (dash == null || dash.solidFrom == 0) {
    yield points;
    return;
  }
  final width = points.first.$2;
  var length = 0.0;
  for (var i = 1; i < points.length; i++) {
    length += (points[i].$1 - points[i - 1].$1).distance;
  }
  if (width <= 0 || length > 32768 * 6 * width) {
    yield points;
    return;
  }
  final phase = dash.phase % 6;
  var drawing = phase < 3;
  var edge = ((drawing ? 3 : 6) - phase) * width;
  var run = [if (drawing) points.first];
  var at = 0.0;
  for (var i = 1; i < points.length; i++) {
    final (a, wa) = points[i - 1];
    final (b, wb) = points[i];
    final distance = (b - a).distance;
    while (edge < at + distance) {
      final t = (edge - at) / distance;
      final end = (Offset.lerp(a, b, t)!, wa + (wb - wa) * t);
      if (drawing) {
        run.add(end);
        yield run;
        run = [];
      } else {
        run = [end];
      }
      drawing = !drawing;
      edge += 3 * width;
    }
    if (points[i] == tip) {
      drawing = true;
      edge = double.infinity;
    }
    if (drawing) run.add(points[i]);
    at += distance;
  }
  if (run.isNotEmpty) yield run;
}
