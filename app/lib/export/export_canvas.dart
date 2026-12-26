import 'dart:ui' as ui;

String exportNumber(double value) {
  if (!value.isFinite) return '0';
  final thousandths = (value * 1000).round();
  if (thousandths == 0) return '0';
  final sign = thousandths < 0 ? '-' : '';
  final magnitude = thousandths.abs();
  final whole = magnitude ~/ 1000;
  final fraction = magnitude % 1000;
  if (fraction == 0) return '$sign$whole';
  var digits = fraction.toString().padLeft(3, '0');
  while (digits.endsWith('0')) {
    digits = digits.substring(0, digits.length - 1);
  }
  return '$sign$whole.$digits';
}

abstract class ExportCanvas implements ui.Canvas {
  ExportCanvas(ui.Rect initialClip) : _clip = initialClip;

  ui.Rect _clip;
  int openClips = 0;
  double scaleFactor = 1;
  double _dx = 0;
  double _dy = 0;
  final _stack = <(double, double, double, ui.Rect, int)>[];

  bool get hasSavedState => _stack.isNotEmpty;

  ui.Offset _map(ui.Offset p) => ui.Offset(p.dx * scaleFactor + _dx, p.dy * scaleFactor + _dy);

  ui.Rect _mapRect(ui.Rect r) => ui.Rect.fromPoints(_map(r.topLeft), _map(r.bottomRight));

  @override
  void save() {
    _stack.add((scaleFactor, _dx, _dy, _clip, openClips));
    openClips = 0;
  }

  @override
  void restore() {
    if (_stack.isEmpty) return;
    final (scale, dx, dy, clip, clips) = _stack.removeLast();
    scaleFactor = scale;
    _dx = dx;
    _dy = dy;
    _clip = clip;
    openClips = clips;
  }

  @override
  void translate(double dx, double dy) {
    _dx += dx * scaleFactor;
    _dy += dy * scaleFactor;
  }

  @override
  void scale(double sx, [double? sy]) {
    assert(sy == null || sy == sx, 'paper is only scaled evenly');
    scaleFactor *= sx;
  }

  @override
  void clipRect(ui.Rect rect, {ui.ClipOp clipOp = ui.ClipOp.intersect, bool doAntiAlias = true}) {
    _clip = _clip.intersect(_mapRect(rect));
    if (_clip.isEmpty) _clip = ui.Rect.zero;
    writeClip(_clip);
    openClips++;
  }

  void writeClip(ui.Rect rect);

  @override
  void drawRect(ui.Rect rect, ui.Paint paint) {
    final stroke = paint.style == ui.PaintingStyle.stroke;
    final r = _mapRect(rect);
    final shown = stroke ? r : r.intersect(_clip);
    if (!shown.overlaps(_clip.inflate(1)) || shown.width < 0 || shown.height < 0) return;
    writeRect(shown, paint, stroke);
  }

  void writeRect(ui.Rect shown, ui.Paint paint, bool stroke);

  List<ui.Offset> visiblePoints(List<ui.Offset> points, double width) {
    final reach = _clip.inflate(width);
    return [for (final p in points.map(_map)) if (reach.contains(p)) p];
  }

  (ui.Offset, ui.Offset)? cutLine(ui.Offset p1, ui.Offset p2, double width) {
    final a = _map(p1);
    final b = _map(p2);
    final box = _clip.inflate(width);
    var t0 = 0.0, t1 = 1.0;
    final d = b - a;
    for (final (p, q) in [
      (-d.dx, a.dx - box.left),
      (d.dx, box.right - a.dx),
      (-d.dy, a.dy - box.top),
      (d.dy, box.bottom - a.dy),
    ]) {
      if (p == 0) {
        if (q < 0) return null;
        continue;
      }
      final t = q / p;
      if (p < 0) {
        if (t > t1) return null;
        if (t > t0) t0 = t;
      } else {
        if (t < t0) return null;
        if (t < t1) t1 = t;
      }
    }
    return (a + d * t0, a + d * t1);
  }
}
