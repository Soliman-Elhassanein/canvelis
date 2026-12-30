import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show PaperPattern;
import '../../theme/brand.dart' show pageTemplateAccentDark, pageTemplateAccentLight, pageTemplateInkDark, pageTemplateInkLight;

double templateDotDiameter(double scale) => (.55 * scale).clamp(1.2, 5);

void paintPageTemplate(Canvas canvas, Rect page, Rect visible, PaperPattern pattern, double scale, bool dark) {
  if (!scale.isFinite || scale <= 0) return;
  final w = page.width / scale;
  final h = page.height / scale;
  final x0 = (visible.left - page.left) / scale;
  final x1 = (visible.right - page.left) / scale;
  final y0 = (visible.top - page.top) / scale;
  final y1 = (visible.bottom - page.top) / scale;
  final ink = dark ? pageTemplateInkDark : pageTemplateInkLight;
  final accent = dark ? pageTemplateAccentDark : pageTemplateAccentLight;
  final rule = Paint()..color = ink.withValues(alpha: .65)..strokeWidth = (.17 * scale).clamp(.8, 2);
  final strong = Paint()..color = ink..strokeWidth = (.24 * scale).clamp(1, 3);
  final red = Paint()..color = accent..strokeWidth = strong.strokeWidth;
  final inset = math.min(10.0, math.min(w, h) * .06);
  Offset point(double x, double y) => page.topLeft + Offset(x, y) * scale;
  void line(double x, double y, double u, double v, [Paint? pen]) {
    if (math.max(x, u) < x0 || math.min(x, u) > x1 || math.max(y, v) < y0 || math.min(y, v) > y1) return;
    canvas.drawLine(point(x, y), point(u, v), pen ?? rule);
  }
  void box(double x, double y, double width, double height) {
    line(x, y, x + width, y);
    line(x, y + height, x + width, y + height);
    line(x, y, x, y + height);
    line(x + width, y, x + width, y + height);
  }
  void rows(double left, double top, double right, double bottom, double step, {bool checks = false}) {
    for (var y = top; y <= bottom; y += step) {
      if (checks) box(left, y - step * .44, step * .44, step * .44);
      line(left + (checks ? step * .8 : 0), y, right, y);
    }
  }
  void number(int n, double x, double y, double size) {
    for (final digit in n.toString().codeUnits) {
      final mask = const [63, 6, 91, 79, 102, 109, 125, 7, 127, 111][digit - 48];
      final r = x + size * .55;
      final mid = y + size / 2;
      final b = y + size;
      if (mask & 1 != 0) line(x, y, r, y, strong);
      if (mask & 2 != 0) line(r, y, r, mid, strong);
      if (mask & 4 != 0) line(r, mid, r, b, strong);
      if (mask & 8 != 0) line(x, b, r, b, strong);
      if (mask & 16 != 0) line(x, mid, x, b, strong);
      if (mask & 32 != 0) line(x, y, x, mid, strong);
      if (mask & 64 != 0) line(x, mid, r, mid, strong);
      x += size * .85;
    }
  }
  switch (pattern) {
    case PaperPattern.calligraphyGuide:
      final wash = Paint()..color = accent.withValues(alpha: .12);
      for (var y = 6.0; y + 12 <= h; y += 18) {
        canvas.drawRect(Rect.fromPoints(point(0, y + 4), point(w, y + 8)), wash);
        for (var j = 0; j < 4; j++) {
          line(0, y + j * 4, w, y + j * 4, j == 2 ? red : rule);
        }
      }
      final shift = h * math.tan(math.pi / 12);
      for (var x = 0.0; x < w + shift; x += 6) {
        line(x, 0, x - shift, h);
      }
    case PaperPattern.checklist:
      line(inset, inset + 4, w - inset, inset + 4, strong);
      rows(inset, inset + 14, w - inset, h - inset, 8, checks: true);
    case PaperPattern.dailyPlanner:
      final split = w * .63;
      final step = (h - 2 * inset) / 18;
      line(inset, inset, w - inset, inset, strong);
      for (var i = 0; i < 17; i++) {
        final y = inset + (i + 1) * step;
        number(i + 6, inset, y - step * .36, math.min(3, step * .28));
        line(inset + 6, y, split - 3, y);
      }
      line(split, inset, split, h - inset);
      rows(split + 3, inset + step, w - inset, h * .53, math.min(step, 8), checks: true);
      line(split + 3, h * .57, w - inset, h * .57, red);
      rows(split + 3, h * .57 + 7, w - inset, h - inset, 7);
    case PaperPattern.dotGrid:
    case PaperPattern.isometricDots:
    case PaperPattern.isometricGrid:
      final dots = pattern != PaperPattern.isometricGrid;
      final iso = pattern != PaperPattern.dotGrid;
      final dx = iso ? 6.0 : 3.5;
      final dy = iso ? dx * math.sqrt(3) / 2 : dx;
      if (dx * scale < 1.2) return;
      final points = <Offset>[];
      for (var j = (y0 / dy).floor(); j <= (y1 / dy).ceil(); j++) {
        final y = j * dy;
        for (var i = (x0 / dx).floor() - 1; i <= (x1 / dx).ceil(); i++) {
          final x = i * dx + (j.isOdd ? dx / 2 : 0);
          if (dots) {
            points.add(point(x, y));
          } else {
            line(x, y, x + dx, y);
            line(x, y, x + dx / 2, y + dy);
            line(x, y, x - dx / 2, y + dy);
          }
        }
      }
      if (dots) {
        canvas.drawPoints(PointMode.points, points, Paint()
          ..color = ink
          ..strokeCap = StrokeCap.round
          ..strokeWidth = templateDotDiameter(scale));
      }
    case PaperPattern.engineeringPaper:
    case PaperPattern.seyes:
      final seyes = pattern == PaperPattern.seyes;
      final step = seyes ? 8.0 : 5.0;
      final sub = seyes ? 4 : 5;
      final fine = step / sub;
      for (var i = 1; i * fine < h; i++) {
        if (i % sub == 0 || fine * scale >= 1.6) line(0, i * fine, w, i * fine, i % sub == 0 ? strong : rule);
      }
      for (var i = 1; i * fine < w; i++) {
        if (i % sub == 0 || (!seyes && fine * scale >= 1.6)) {
          line(i * fine, 0, i * fine, h, i % sub == 0 ? strong : rule);
        }
      }
      if (seyes) line(w * .16, 0, w * .16, h, red);
    case PaperPattern.guitarTablature:
      for (var y = inset; y + 12.5 <= h - inset; y += 26) {
        for (var j = 0; j < 6; j++) {
          line(inset, y + j * 2.5, w - inset, y + j * 2.5);
        }
        line(inset, y, inset, y + 12.5, strong);
        line(w - inset, y, w - inset, y + 12.5, strong);
      }
    case PaperPattern.handwritingPractice:
      for (var y = 5.0; y + 12 < h; y += 19) {
        line(0, y, w, y);
        for (var x = 0.0; x < w; x += 4) {
          line(x, y + 4, x + 2, y + 4);
        }
        line(0, y + 8, w, y + 8, red);
        line(0, y + 12, w, y + 12);
      }
    case PaperPattern.hexagonGrid:
      const r = 4.0;
      final dy = r * math.sqrt(3);
      if (dy * scale < 2) return;
      for (var i = (x0 / (r * 1.5)).floor() - 1; i <= (x1 / (r * 1.5)).ceil() + 1; i++) {
        final x = i * r * 1.5;
        for (var j = (y0 / dy).floor() - 1; j <= (y1 / dy).ceil() + 1; j++) {
          final y = dy * (j + (i.isOdd ? .5 : 0));
          line(x - r, y, x - r / 2, y - dy / 2);
          line(x - r / 2, y - dy / 2, x + r / 2, y - dy / 2);
          line(x + r / 2, y - dy / 2, x + r, y);
        }
      }
    case PaperPattern.pleadingPaper:
      final step = (h - 2 * inset) / 28;
      line(w * .16, 0, w * .16, h, strong);
      line(w * .16 + 1, 0, w * .16 + 1, h);
      line(w - inset, 0, w - inset, h, strong);
      final size = math.min(3.0, step * .45);
      for (var i = 0; i < 28; i++) {
        number(i + 1, w * .16 - size * 2.5, inset + i * step, size);
      }
    case PaperPattern.polarGrid:
      final radius = math.min(w, h) * .44;
      final center = page.center;
      for (var i = 0; i < 36; i++) {
        canvas.drawLine(center, center + Offset.fromDirection(i * math.pi / 18, radius * scale), rule);
      }
      for (var i = 1; i <= 10; i++) {
        final r = radius * scale * i / 10;
        final segments = (math.sqrt(r) * 5).ceil().clamp(48, 720);
        var previous = center + Offset(r, 0);
        for (var j = 1; j <= segments; j++) {
          final next = center + Offset.fromDirection(j * 2 * math.pi / segments, r);
          canvas.drawLine(previous, next, i.isEven ? strong : rule);
          previous = next;
        }
      }
    case PaperPattern.ruledWithMargin:
      rows(0, 12, w, h, 8);
      line(w * .15, 0, w * .15, h, red);
    case PaperPattern.semiLogPaper:
      for (var x = 0.0; x < w; x += 5) {
        line(x, 0, x, h);
      }
      final band = h / 3;
      for (var i = 1; i <= 3; i++) {
        for (var j = 1; j < 10; j++) {
          final y = i * band - math.log(j) / math.ln10 * band;
          line(0, y, w, y, j == 1 ? strong : rule);
        }
      }
    case PaperPattern.storyboard:
    case PaperPattern.weeklyPlanner:
      final weekly = pattern == PaperPattern.weeklyPlanner;
      final columns = w > h ? (weekly ? 4 : 3) : 2;
      final count = weekly ? 8 : 6;
      final cellW = (w - inset) / columns;
      final cellH = (h - inset) / (count ~/ columns);
      for (var i = 0; i < count; i++) {
        final x = inset + i % columns * cellW;
        final y = inset + (i ~/ columns) * cellH;
        box(x, y, cellW - inset, weekly ? cellH - inset : cellH * .53);
        if (weekly && i < 7) number(i + 1, x + 2, y + 2, math.min(3, cellH * .1));
        final gap = math.min(6.0, cellH * .1);
        rows(x + 1, y + (weekly ? gap * 2 : cellH * .62), x + cellW - inset - 1, y + cellH - inset - 1, gap);
      }
    case PaperPattern.twoPointPerspective:
      final horizon = h * .4;
      for (var i = -8; i <= 12; i++) {
        final y = horizon + i * h / 14;
        line(-w * .2, horizon, w, y);
        line(w * 1.2, horizon, 0, y);
      }
      line(0, horizon, w, horizon, red);
    default:
      return;
  }
}
