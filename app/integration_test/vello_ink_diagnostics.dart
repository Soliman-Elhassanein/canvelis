import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut;
import 'package:flutter/foundation.dart';

import 'vello_parity.dart';

String pixelDetail(Uint8List reference, Uint8List shown, int width, int i) {
  final pixel = i ~/ 4;
  return '(${pixel % width},${pixel ~/ width}) RGBA expected ${reference.sublist(i, i + 4)} '
      'observed ${shown.sublist(i, i + 4)}';
}

Future<({int inside, double edges, int draws})> inspectInk(
  FlutterPresenter presenter,
  FrameOut frame,
  String step,
) async {
  final ratio = presenter.pixelRatio;
  final reference = await shot(presenter, frame, ratio, vello: false);
  final before = presenter.vello!.debugDraws;
  final shown = await shot(presenter, frame, ratio, vello: true);
  final draws = presenter.vello!.debugDraws - before;
  final width = (presenter.viewport.width * ratio).round();
  final result = comparePixels(reference, shown, width);
  debugPrint('$step ratio=$ratio draws=$draws inside=${result.inside} edges=${result.edges}');
  if (result.inside > 0 || result.edges >= 0.15) {
    final height = reference.length ~/ 4 ~/ width;
    String? firstInside, firstEdge;
    var worstInside = 0, worstEdge = 0;
    var minX = width, maxX = -1;
    for (var i = 0; i < reference.length; i += 4) {
      var gap = 0;
      for (var c = i; c < i + 4; c++) {
        gap = math.max(gap, (reference[c] - shown[c]).abs());
      }
      if (gap <= 3) continue;
      final x = i ~/ 4 % width, y = i ~/ 4 ~/ width;
      var spread = 0;
      for (var ny = math.max(0, y - 1); ny <= math.min(height - 1, y + 1); ny++) {
        for (var nx = math.max(0, x - 1); nx <= math.min(width - 1, x + 1); nx++) {
          final j = (ny * width + nx) * 4;
          for (var c = 0; c < 4; c++) {
            spread = math.max(spread, (reference[i + c] - reference[j + c]).abs());
          }
        }
      }
      if (spread > 8) {
        firstEdge ??= '${pixelDetail(reference, shown, width, i)} gap=$gap spread=$spread';
        worstEdge = math.max(worstEdge, gap);
      } else {
        minX = math.min(minX, x);
        maxX = math.max(maxX, x);
        firstInside ??= '${pixelDetail(reference, shown, width, i)} gap=$gap spread=$spread '
            '${_outlineCrossings(presenter.vello!, frame, ratio, x, y)}';
        worstInside = math.max(worstInside, gap);
      }
    }
    debugPrint('$step first interior=$firstInside max=$worstInside xRange=${maxX < 0 ? "none" : "$minX..$maxX"} '
        'first edge=$firstEdge max=$worstEdge');
    if (const bool.fromEnvironment('VELLO_SAMPLE_PROBE') && frame.activeStyle == null) {
      await _probeSampling(presenter, frame, reference, shown, width, step);
    }
  }
  return (inside: result.inside, edges: result.edges, draws: draws);
}

String _outlineCrossings(VelloTiles cache, FrameOut frame, double ratio, int x, int y) {
  final crossings = <String>[];
  for (final tile in frame.tiles) {
    final ink = cache.inkOf(tile.id);
    if (ink == null) continue;
    final t = tile.transform;
    final localX = ((x + 0.5) / ratio - t.translateX) / t.scale;
    final points = ink.points;
    for (var c = 0; c < ink.counts.length; c++) {
      final start = ink.contourOffsets[c], end = ink.contourOffsets[c + 1];
      for (int i = start, j = end - 2; i < end; j = i, i += 2) {
        final a = points[j], b = points[i];
        if ((a > localX) == (b > localX)) continue;
        final localY = points[j + 1] + (points[i + 1] - points[j + 1]) * (localX - a) / (b - a);
        final row = (localY * t.scale + t.translateY) * ratio;
        if (row <= y || row >= y + 1) continue;
        final bounds = ink.contourBounds;
        final fromEnd = math.min(localX - bounds[c * 4], bounds[c * 4 + 2] - localX) * t.scale * ratio;
        crossings.add('tile=${tile.id} contour=$c y=${row.toStringAsFixed(4)} '
            'fromXEnd=${fromEnd.toStringAsFixed(2)}px');
      }
    }
  }
  return 'outline crossings at x=${x + 0.5}: $crossings';
}

class _SamplingCanvas implements ui.Canvas {
  _SamplingCanvas(this.control, this.nearest);

  final ui.Canvas control;
  final ui.Canvas nearest;
  double maxPhase = 0;
  double maxStretch = 0;

  @override
  void drawImageRect(ui.Image image, ui.Rect src, ui.Rect dst, ui.Paint paint) {
    final matrix = control.getTransform();
    final left = dst.left * matrix[0] + matrix[12];
    final top = dst.top * matrix[5] + matrix[13];
    maxPhase = math.max(maxPhase, math.max((left - left.round()).abs(), (top - top.round()).abs()));
    maxStretch = math.max(maxStretch, math.max(
        (dst.width * matrix[0] - src.width).abs(), (dst.height * matrix[5] - src.height).abs()));
    control.drawImageRect(image, src, dst, paint);
    nearest.drawImageRect(image, src, dst, ui.Paint()
      ..blendMode = paint.blendMode
      ..filterQuality = ui.FilterQuality.none);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _probeSampling(FlutterPresenter presenter, FrameOut frame, Uint8List reference,
    Uint8List shown, int width, String step) async {
  final cache = presenter.vello!;
  final ratio = presenter.pixelRatio;
  final size = presenter.viewport;
  final paper = frame.infinitePaper;
  if (paper == null || frame.tiles.isEmpty || !frame.tiles.every((tile) => cache.canPaint(tile, ratio))) {
    debugPrint('$step sampling probe lacks exact committed coverage');
    return;
  }
  final control = ui.PictureRecorder(), nearest = ui.PictureRecorder();
  final pair = _SamplingCanvas(ui.Canvas(control), ui.Canvas(nearest));
  final targets = [pair.control, pair.nearest];
  for (final canvas in targets) {
    canvas.scale(ratio);
    canvas.drawColor(ui.Color(paper.paperColor), ui.BlendMode.src);
  }
  for (final tile in frame.tiles) {
    final t = tile.transform;
    final dx = t.translateX * ratio, dy = t.translateY * ratio;
    debugPrint('$step tile=${tile.id} exactScale=${t.scale * ratio} '
        'phase=(${dx - dx.roundToDouble()},${dy - dy.roundToDouble()})');
    for (final canvas in targets) {
      canvas.save();
      canvas.translate(t.translateX, t.translateY);
      canvas.scale(t.scale);
    }
    cache.paint(pair, tile, ratio);
    for (final canvas in targets) {
      canvas.restore();
    }
  }
  final baseline = Uint8List.sublistView(await picturePixels(control.endRecording(), size, ratio));
  final candidate = Uint8List.sublistView(await picturePixels(nearest.endRecording(), size, ratio));
  debugPrint('$step max destination phase=${pair.maxPhase}px max extent change=${pair.maxStretch}px');
  if (!listEquals(baseline, shown)) {
    debugPrint('$step sampling probe inconclusive: isolated control differs from presenter');
    return;
  }
  final result = comparePixels(reference, candidate, width);
  debugPrint('$step identical control, nearest inside=${result.inside} edges=${result.edges} '
      'unchanged=${listEquals(baseline, candidate)}');
}
