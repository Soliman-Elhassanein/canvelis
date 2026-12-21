import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show velloScreenRuns;
import 'highlighter.dart';
import 'vello_screen_ink.dart';

typedef PreviewLine = ({Float32List points, double width, int color, bool highlighter, int group});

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
  final points = <double>[];
  final counts = <int>[];
  var blend = ui.BlendMode.srcOver;
  int? group;

  void flush() {
    if (words.isEmpty) return;
    final commands = Uint32List.fromList(words);
    final values = Float64List.fromList(widths);
    final lengths = Uint32List.fromList(counts);
    for (var y = 0; y < height; y += 1024) {
      for (var x = 0; x < width; x += 1024) {
        final local = Float32List(points.length);
        for (var i = 0; i < points.length; i += 2) {
          local[i] = points[i] - x;
          local[i + 1] = points[i + 1] - y;
        }
        final runs = velloScreenRuns(
          width: math.min(width - x, 1024),
          height: math.min(height - y, 1024),
          words: commands,
          values: values,
          points: local,
          counts: lengths,
        );
        if (runs == null) throw StateError('Vello refused preview ink');
        ScreenInk.drawRuns(canvas, runs, x, y, blend, ratio);
      }
    }
    words.clear();
    widths.clear();
    points.clear();
    counts.clear();
  }

  for (final stroke in strokes) {
    final pts = stroke.points;
    if (pts.length < 2) continue;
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
    for (var i = 0; i + 1 < pts.length; i += 2) {
      points.add(pts[i] * size.width * ratio);
      points.add(pts[i + 1] * size.height * ratio);
    }
  }
  flush();
}
