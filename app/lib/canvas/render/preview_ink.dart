import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;
import 'vello_tiles.dart' show InkPoints;
import 'highlighter.dart';
import 'vello_screen_ink.dart';

typedef PreviewLine = ({Float32List points, double width, int color, bool highlighter, bool fill, int group});

void paintPreviewInk(
  ui.Canvas canvas,
  ui.Size size,
  Iterable<PreviewLine> strokes, {
  required double ratio,
  required HighlighterOverlap overlap,
  required bool Function(double, double) darkPaper,
}) {
  if (size.isEmpty) return;
  final width = (size.width * ratio).ceil();
  final height = (size.height * ratio).ceil();
  final words = <int>[];
  final widths = <double>[];
  final points = InkPoints();
  final bounds = <ui.Rect>[];
  final counts = <int>[];
  var blend = ui.BlendMode.srcOver;
  int? group;

  void flush() {
    if (words.isEmpty) return;
    ScreenInk.rasterTiles(0, 0, width, height, words, Float64List.fromList(widths), points, counts, bounds, (runs, x, y) {
      if (runs == null) throw StateError('Vello refused preview ink');
      ScreenInk.drawRuns(canvas, runs, x, y, blend, ratio);
    });
    bounds.clear();
    words.clear();
    widths.clear();
    points.length = 0;
    counts.clear();
  }

  for (final stroke in strokes) {
    final pts = stroke.points;
    if (pts.length < 2) continue;
    if (stroke.fill) {
      flush();
      final path = ui.Path();
      for (var i = 0; i + 1 < pts.length; i += 2) {
        final x = pts[i] * size.width, y = pts[i + 1] * size.height;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path..close(), ui.Paint()..color = ui.Color(stroke.color));
      continue;
    }
    final dark = stroke.highlighter && darkPaper(pts[0], pts[1]);
    final (color, nextBlend) = inkPaint(
      stroke.color,
      highlighter: stroke.highlighter,
      darkPaper: dark,
      overlap: overlap,
    );
    final nextGroup = nextBlend == ui.BlendMode.multiply ? stroke.group : null;
    if (nextBlend != blend || nextGroup != group || blend == ui.BlendMode.darken) flush();
    group = nextGroup;
    blend = nextBlend;
    final lineWidth = stroke.width * ratio;
    const strokeOp = 7;
    if (!stroke.highlighter &&
        color >>> 24 == 255 &&
        words.isNotEmpty &&
        words[words.length - 2] == color &&
        widths.last == lineWidth) {
      words.last++;
    } else {
      words.addAll([strokeOp, color, 1]);
      widths.add(lineWidth);
    }
    counts.add(pts.length ~/ 2);
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (var i = 0; i + 1 < pts.length; i += 2) {
      final x = pts[i] * size.width * ratio, y = pts[i + 1] * size.height * ratio;
      points.add(x, y);
      left = math.min(left, x);
      top = math.min(top, y);
      right = math.max(right, x);
      bottom = math.max(bottom, y);
    }
    if (width > 1024 || height > 1024) bounds.add(ui.Rect.fromLTRB(left, top, right, bottom).inflate(lineWidth / 2));
  }
  flush();
}
