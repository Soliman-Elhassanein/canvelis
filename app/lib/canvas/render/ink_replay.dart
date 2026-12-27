import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show FrameOut, ReplayGroup, ReplayStroke;
import 'highlighter.dart';
import 'paper_painter.dart' show isDarkPaper;
import 'retained_ink.dart' show pageRect, selectionDark;

const _hold = 16800;

int replayCount(int start, int end, int points, int at) {
  if (at < start) return 0;
  if (at >= end + _hold) return -1;
  if (at >= end) return points;
  return 1 + ((points - 1) * (at - start) ~/ (end - start));
}

typedef ReplayLoader = List<ReplayStroke> Function(int group, (int, int)? prefix);
typedef _Key = (BigInt, int, BigInt, bool, HighlighterOverlap);
typedef _Placed = (ReplayGroup, Rect?, _Group);

Path _outline(ReplayStroke stroke) {
  final path = Path();
  var i = 0;
  final points = stroke.points;
  for (final n in stroke.contours) {
    path.addPolygon([for (var j = 0; j < n; j++) Offset(points[i++], points[i++])], true);
  }
  return path;
}

class _Stroke {
  _Stroke(ReplayStroke data, bool dark, HighlighterOverlap overlap)
      : path = _outline(data), highlight = data.highlight, start = data.start.toInt(), end = data.end.toInt(), count = data.count {
    final (color, blend) = inkPaint(data.color, highlighter: data.highlight, darkPaper: dark, overlap: overlap);
    normal = Paint()..color = Color(color)..blendMode = blend;
    faint = Paint()..color = normal.color.withValues(alpha: normal.color.a * .16)..blendMode = blend;
  }

  final int start, end, count;
  final Path path;
  final bool highlight;
  late final Paint normal, faint;
  int _length = 0;
  Path? _prefix;

  Path prefix(int n, Path Function() build) {
    if (n == count) return path;
    if (_length != n) {
      _prefix = build();
      _length = n;
    }
    return _prefix!;
  }
}

class _Group {
  _Group(List<ReplayStroke> data, this.dark, this.overlap)
      : strokes = [for (final s in data) _Stroke(s, dark, overlap)] {
    start = strokes.map((s) => s.start).reduce(math.min);
    end = strokes.map((s) => s.end).reduce(math.max) + _hold;
    normal = picture(false);
    faint = picture(true);
  }

  final bool dark;
  final HighlighterOverlap overlap;
  final List<_Stroke> strokes;
  late final int start, end;
  late final ui.Picture normal, faint;

  ui.Picture picture(bool future) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    for (var i = 0; i < strokes.length;) {
      final s = strokes[i++];
      final paint = future ? s.faint : s.normal;
      var path = s.path;
      if (!s.highlight && s.normal.color.a == 1) {
        var bounds = path.getBounds();
        while (i < strokes.length) {
          final next = strokes[i];
          if (next.highlight || next.normal.color != s.normal.color) break;
          final box = next.path.getBounds();
          if (bounds.overlaps(box)) break;
          bounds = bounds.expandToInclude(box);
          if (identical(path, s.path)) path = Path.from(path);
          path.addPath(next.path, Offset.zero);
          i++;
        }
      }
      canvas.drawPath(path, paint);
    }
    return recorder.endRecording();
  }

  void dispose() {
    normal.dispose();
    faint.dispose();
  }
}

class InkReplay {
  final _groups = <_Key, _Group>{};
  List<_Placed> _shown = const [];
  int _sample = 0;
  List<_Still> _still = const [];

  Widget? layer(FrameOut? visible, FrameOut current, BigInt? sample, Color accent, HighlighterOverlap overlap, ReplayLoader load) {
    final groups = visible?.replay;
    if (visible == null || groups == null) {
      dispose();
      return null;
    }
    final readyFrame = listEquals(groups, current.replay);
    if (readyFrame && (identical(groups, current.replay) || _shown.isEmpty)) {
      final keep = <_Key>{};
      _shown = [];
      for (final group in groups) {
        final page = visible.pages.where((p) => p.pageId == group.page).firstOrNull;
        final dark = page == null ? selectionDark(visible) : isDarkPaper(page.paper.paperColor);
        final key = (group.revision, group.first, group.members, dark, overlap);
        keep.add(key);
        final ready = _groups.putIfAbsent(key, () => _Group(load(group.index, null), dark, overlap));
        _shown.add((group, page == null ? null : pageRect(page), ready));
      }
      for (final key in _groups.keys.toSet().difference(keep)) {
        _groups.remove(key)!.dispose();
      }
    }
    if (readyFrame && sample != null) _sample = sample.toInt();
    final still = <_Still>[];
    final active = <_Placed>[];
    for (final placed in _shown) {
      final group = placed.$3;
      if (_sample < group.start || _sample >= group.end) {
        still.add((placed, _sample < group.start));
      } else {
        active.add(placed);
      }
    }
    final shift = _translation(_still, still);
    if (shift == null) _still = still;
    return Positioned.fill(child: IgnorePointer(child: Stack(
      key: const ValueKey('ink-replay'), alignment: Alignment.topLeft, fit: StackFit.expand, children: [
        Transform.translate(offset: shift ?? Offset.zero, child: RepaintBoundary(
          child: CustomPaint(painter: _StillPainter(_still), willChange: true),
        )),
        if (active.isNotEmpty) RepaintBoundary(child: CustomPaint(
          willChange: true, painter: _Painter(active, _sample, accent, load),
        )),
      ],
    )));
  }

  void dispose() {
    for (final group in _groups.values) {
      group.dispose();
    }
    _groups.clear();
    _shown = const [];
    _still = const [];
  }
}

typedef _Still = (_Placed, bool);

Offset? _translation(List<_Still> previous, List<_Still> next) {
  if (previous.length != next.length) return null;
  Offset? delta;
  for (var i = 0; i < next.length; i++) {
    final ((a, clip, group), faint) = previous[i];
    final ((b, rect, current), future) = next[i];
    if (group != current || faint != future || a.scale != b.scale) return null;
    final move = Offset(b.x - a.x, b.y - a.y);
    delta ??= move;
    if ((move - delta).distanceSquared > 1e-10 || clip?.shift(delta) != rect) return null;
  }
  return delta ?? Offset.zero;
}

void _place(Canvas canvas, ReplayGroup place, Rect? clip) {
  canvas.save();
  if (clip != null) canvas.clipRect(clip);
  canvas.translate(place.x, place.y);
  canvas.scale(place.scale);
}

class _StillPainter extends CustomPainter {
  _StillPainter(this.groups);
  final List<_Still> groups;

  @override
  void paint(Canvas canvas, Size size) {
    for (final ((place, clip, group), future) in groups) {
      _place(canvas, place, clip);
      canvas.drawPicture(future ? group.faint : group.normal);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_StillPainter oldDelegate) => groups != oldDelegate.groups;
}

class _Painter extends CustomPainter {
  _Painter(this.groups, this.sample, this.accent, this.load);

  final List<_Placed> groups;
  final int sample;
  final Color accent;
  final ReplayLoader load;

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint()..color = accent;
    final edge = Paint()..color = accent..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round;
    for (final (place, clip, group) in groups) {
      _place(canvas, place, clip);
      edge.strokeWidth = 1.5 / place.scale;
      for (final (i, s) in group.strokes.indexed) {
        final n = replayCount(s.start, s.end, s.count, sample);
        if (n <= 0) {
          canvas.drawPath(s.path, n == 0 ? s.faint : s.normal);
        } else {
          final prefix = s.prefix(n, () {
            final part = load(place.index, (i, n));
            return part.isEmpty ? s.path : _outline(part.first);
          });
          if (s.highlight) {
            final (color, blend) = inkPaint(accent.toARGB32(), highlighter: true, darkPaper: group.dark, overlap: group.overlap);
            canvas.drawPath(prefix, Paint()..color = Color(color)..blendMode = blend);
          } else {
            canvas.drawPath(prefix, fill);
            canvas.drawPath(prefix, edge);
          }
        }
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_Painter oldDelegate) =>
      sample != oldDelegate.sample || accent != oldDelegate.accent || !listEquals(groups, oldDelegate.groups);
}
