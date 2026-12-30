import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show Listenable, listEquals, mapEquals;
import 'package:flutter/material.dart' show Colors;
import 'package:flutter/widgets.dart';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show EmbedFrame, FrameOut, PageFrameOut, ReplayGroup, ReplayStroke;
import 'highlighter.dart';
import 'pinned_card.dart' show PinnedCard, ReplayCards, clipOutCards;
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
typedef _Key = (BigInt?, BigInt, int, BigInt, bool, HighlighterOverlap);
typedef ReplayActivePainter = void Function(Canvas canvas, PageFrameOut page, bool desk);
typedef ReplayCardPainter = void Function(Canvas canvas, EmbedFrame card, bool desk);
typedef _Above = void Function(Canvas canvas, Size size);
typedef _Placed = (ReplayGroup, Rect?, _Group, List<RRect>, _Above?);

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
      : path = _outline(data), highlight = data.highlight, offsets = data.sampleOffsets,
        start = data.start.toInt(), end = data.end.toInt(), count = data.count {
    final (color, blend) = inkPaint(data.color, highlighter: data.highlight, darkPaper: dark, overlap: overlap);
    normal = Paint()..color = Color(color)..blendMode = blend;
    faint = Paint()..color = normal.color.withValues(alpha: normal.color.a * .16)..blendMode = blend;
  }

  final int start, end, count;
  final List<int>? offsets;
  final Path path;
  final bool highlight;
  late final Paint normal, faint;
  int _length = 0;
  Path? _prefix;

  bool get permanent => count == 0;

  int countAt(int sample) {
    if (permanent) return -1;
    final times = offsets;
    if (times == null || sample < start || sample >= end) return replayCount(start, end, count, sample);
    var lo = 0;
    var hi = times.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (times[mid] <= sample - start) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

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
  _Group(List<ReplayStroke> data, bool dark, HighlighterOverlap overlap)
      : strokes = [for (final s in data) _Stroke(s, dark, overlap)] {
    final timed = strokes.where((s) => !s.permanent);
    start = timed.isEmpty ? 0 : timed.map((s) => s.start).reduce(math.min);
    end = timed.isEmpty ? 0 : timed.map((s) => s.end).reduce(math.max) + _hold;
    normal = picture(false);
    faint = picture(true);
  }

  final List<_Stroke> strokes;
  late final int start, end;
  late final Rect bounds = strokes.map((s) => s.path.getBounds()).reduce((a, b) => a.expandToInclude(b));

  late final ui.Picture normal, faint;

  bool active(int sample) => sample >= start && sample < end;

  ui.Picture picture(bool future) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    for (var i = 0; i < strokes.length;) {
      final s = strokes[i++];
      final paint = future && !s.permanent ? s.faint : s.normal;
      var path = s.path;
      if (!s.highlight && s.normal.color.a == 1) {
        var bounds = path.getBounds();
        while (i < strokes.length) {
          final next = strokes[i];
          if (next.highlight || next.normal.color != s.normal.color || next.permanent != s.permanent) break;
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
  final _overflow = <BigInt, List<_Placed>>{};
  Map<BigInt, List<(int, EmbedFrame)>> _desk = const {};
  PageFrameOut? _activeDesk, _activePage;
  List<Rect> _pages = const [];
  int _sample = 0;
  List<List<_Still>> _still = const [];

  Widget? layer(FrameOut? visible, FrameOut current, BigInt? sample, Color accent, HighlighterOverlap overlap, ReplayLoader load,
      {BigInt? take, ReplayCardPainter? paintCard, ReplayActivePainter? paintActive, Listenable? repaint}) {
    final groups = visible?.replay;
    if (visible == null || groups == null) {
      dispose();
      return null;
    }
    final readyFrame = listEquals(groups, current.replay);
    if (readyFrame && (identical(groups, current.replay) || _shown.isEmpty)) {
      final keep = <_Key>{};
      final plan = ReplayCards(visible);
      _shown = [];
      _overflow.clear();
      _activeDesk = paintActive == null ? null : plan.activeDesk;
      _activePage = paintActive == null ? null : plan.activePage;
      _desk = paintCard == null ? const {} : plan.desk;
      _pages = visible.pages.map(pageRect).toList();
      for (final page in visible.pages) {
        if (page.hasOverflow) _overflow[page.pageId] = [];
      }
      for (final group in groups) {
        final page = visible.pages.where((p) => p.pageId == group.page).firstOrNull;
        final dark = page == null ? selectionDark(visible) : isDarkPaper(page.paper.paperColor);
        final key = (take, group.revision, group.first, group.members, dark, overlap);
        keep.add(key);
        final ready = _groups.putIfAbsent(key, () => _Group(load(group.index, null), dark, overlap));
        final clip = page == null ? null : pageRect(page);
        final cards = page?.pinnedEmbeds ?? visible.pinnedEmbeds;
        final from = group.cardsBelow;
        final covers = from == null ? const <RRect>[] : [
          for (final card in cards.skip(from))
            if (!card.seeThrough && card.inkFrom != null) card.card,
        ];
        final above = plan.above[group.index];
        void paintAbove(Canvas canvas, Size size) {
          for (final card in above!) {
            canvas.save();
            if (clip != null) canvas.clipRect(clip);
            clipOutCards(canvas, [
              for (final later in cards.skip(cards.indexOf(card) + 1))
                if (!later.seeThrough && later.inkFrom != null) later.card,
            ], size);
            paintCard!(canvas, card, false);
            canvas.restore();
          }
        }
        final _Placed placed = (group, clip, ready, covers, above == null || paintCard == null ? null : paintAbove);
        _shown.add(placed);
        if (clip != null && page?.hasOverflow == true) {
          final box = ready.bounds;
          final x = group.x, y = group.y, scale = group.scale;
          if (x + box.left * scale < clip.left || x + box.right * scale > clip.right ||
              y + box.top * scale < clip.top || y + box.bottom * scale > clip.bottom) {
            _overflow[group.page]!.add(placed);
          }
        }
      }
      _overflow.removeWhere((page, ink) => ink.isEmpty && !_desk.containsKey(page) && page != _activeDesk?.pageId);
      for (final key in _groups.keys.toSet().difference(keep)) {
        _groups.remove(key)!.dispose();
      }
    }
    if (readyFrame && sample != null) _sample = sample.toInt();
    final layers = <Widget>[];
    if (_overflow.isNotEmpty) {
      layers.add(RepaintBoundary(child: CustomPaint(
        willChange: true, painter: _DeskPainter(Map.of(_overflow), _desk, _pages, _sample, accent, load, paintCard, _activeDesk, paintActive,
            repaint: _desk.isEmpty ? null : repaint),
      )));
    }
    final retained = <List<_Still>>[];
    void stillRun(int start, int end) {
      if (start == end) return;
      final still = [for (var i = start; i < end; i++) (_shown[i], _sample < _shown[i].$3.start)];
      final previous = _still.elementAtOrNull(retained.length);
      final shift = previous == null ? null : _translation(previous, still);
      retained.add(shift == null ? still : previous!);
      layers.add(Transform.translate(offset: shift ?? Offset.zero, child: RepaintBoundary(
        child: CustomPaint(painter: _StillPainter(retained.last, repaint: repaint), willChange: true),
      )));
    }

    final first = _shown.indexWhere((p) => p.$3.active(_sample));
    if (first < 0) {
      stillRun(0, _shown.length);
    } else {
      final end = _shown.lastIndexWhere((p) => p.$3.active(_sample)) + 1;
      stillRun(0, first);
      layers.add(RepaintBoundary(child: CustomPaint(
        willChange: true, painter: _Painter(_shown.sublist(first, end), _sample, accent, load, repaint: repaint),
      )));
      stillRun(end, _shown.length);
    }
    _still = retained;
    if (_activePage case final page? when paintActive != null) {
      layers.add(CustomPaint(painter: _ActivePainter(page, paintActive), willChange: true));
    }
    return Positioned.fill(child: IgnorePointer(child: Stack(
      key: const ValueKey('ink-replay'), alignment: Alignment.topLeft, fit: StackFit.expand, children: layers,
    )));
  }

  void dispose() {
    for (final group in _groups.values) {
      group.dispose();
    }
    _groups.clear();
    _overflow.clear();
    _desk = const {};
    _activeDesk = null;
    _activePage = null;
    _pages = const [];
    _shown = const [];
    _still = const [];
  }
}

typedef _Still = (_Placed, bool);

Offset? _translation(List<_Still> previous, List<_Still> next) {
  if (previous.length != next.length) return null;
  Offset? delta;
  for (var i = 0; i < next.length; i++) {
    final ((a, clip, group, cards, oldAbove), faint) = previous[i];
    final ((b, rect, current, covers, above), future) = next[i];
    if (group != current || faint != future || a.scale != b.scale) return null;
    final move = Offset(b.x - a.x, b.y - a.y);
    if (oldAbove != null || above != null || !listEquals(cards, covers) || (cards.isNotEmpty && move != Offset.zero)) return null;
    delta ??= move;
    if ((move - delta).distanceSquared > 1e-10 || clip?.shift(delta) != rect) return null;
  }
  return delta ?? Offset.zero;
}

void _place(Canvas canvas, ReplayGroup place, Rect? clip, List<RRect> covers, Size size) {
  canvas.save();
  if (clip != null) canvas.clipRect(clip);
  clipOutCards(canvas, covers, size);
  canvas.translate(place.x, place.y);
  canvas.scale(place.scale);
}

class _StillPainter extends CustomPainter {
  _StillPainter(this.groups, {super.repaint});
  final List<_Still> groups;

  @override
  void paint(Canvas canvas, Size size) {
    for (final ((place, clip, group, covers, above), future) in groups) {
      _place(canvas, place, clip, covers, size);
      canvas.drawPicture(future ? group.faint : group.normal);
      canvas.restore();
      above?.call(canvas, size);
    }
  }

  @override
  bool shouldRepaint(_StillPainter oldDelegate) => groups != oldDelegate.groups;
}

class _Painter extends CustomPainter {
  _Painter(this.groups, this.sample, this.accent, this.load, {super.repaint});

  final List<_Placed> groups;
  final int sample;
  final Color accent;
  final ReplayLoader load;

  @override
  void paint(Canvas canvas, Size size) => draw(canvas, size, desk: false);

  void draw(Canvas canvas, Size size, {required bool desk, void Function(int?)? cardsBelow}) {
    final fill = Paint()..color = accent;
    final edge = Paint()..color = accent..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round;
    for (final (place, clip, group, covers, above) in groups) {
      cardsBelow?.call(place.cardsBelow);
      _place(canvas, place, desk ? null : clip, cardsBelow == null ? covers : const [], size);
      if (!group.active(sample)) {
        canvas.drawPicture(sample < group.start ? group.faint : group.normal);
        canvas.restore();
        if (!desk) above?.call(canvas, size);
        continue;
      }
      edge.strokeWidth = 1.5 / place.scale;
      for (final (i, s) in group.strokes.indexed) {
        final n = s.countAt(sample);
        if (n <= 0) {
          canvas.drawPath(s.path, n == 0 ? s.faint : s.normal);
        } else {
          final prefix = s.prefix(n, () {
            final part = load(place.index, (i, n));
            return part.isEmpty ? s.path : _outline(part.first);
          });
          if (s.highlight) {
            canvas.drawPath(prefix, s.normal);
          } else {
            canvas.drawPath(prefix, fill);
            canvas.drawPath(prefix, edge);
          }
        }
      }
      canvas.restore();
      if (!desk) above?.call(canvas, size);
    }
  }

  @override
  bool shouldRepaint(_Painter oldDelegate) =>
      sample != oldDelegate.sample || accent != oldDelegate.accent || !listEquals(groups, oldDelegate.groups);
}

class _ActivePainter extends CustomPainter {
  _ActivePainter(this.page, this.paintActive);

  final PageFrameOut page;
  final ReplayActivePainter paintActive;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(pageRect(page));
    paintActive(canvas, page, false);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ActivePainter oldDelegate) => !identical(page, oldDelegate.page);
}

class _DeskPainter extends CustomPainter {
  _DeskPainter(this.sheets, this.cards, this.pages, this.sample, this.accent, this.load, this.paintCard, this.active, this.paintActive, {super.repaint});

  final Map<BigInt, List<_Placed>> sheets;
  final Map<BigInt, List<(int, EmbedFrame)>> cards;
  final ReplayCardPainter? paintCard;
  final PageFrameOut? active;
  final ReplayActivePainter? paintActive;
  final List<Rect> pages;
  final int sample;
  final Color accent;
  final ReplayLoader load;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    for (final page in pages) {
      canvas.clipRect(page, clipOp: ui.ClipOp.difference);
    }
    final faint = Paint()..color = Colors.white.withValues(alpha: 0.32);
    for (final MapEntry(key: page, value: groups) in sheets.entries) {
      canvas.saveLayer(Offset.zero & size, faint);
      final past = cards[page] ?? const <(int, EmbedFrame)>[];
      var next = 0;
      void drawCards(int? end) {
        while (next < past.length && (end == null || past[next].$1 < end)) {
          paintCard!(canvas, past[next++].$2, true);
        }
      }
      _Painter(groups, sample, accent, load).draw(canvas, size, desk: true, cardsBelow: past.isEmpty ? null : drawCards);
      drawCards(null);
      if (active?.pageId == page) paintActive?.call(canvas, active!, true);
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DeskPainter oldDelegate) =>
      sample != oldDelegate.sample || accent != oldDelegate.accent || !listEquals(pages, oldDelegate.pages) ||
      !identical(active, oldDelegate.active) || !mapEquals(sheets, oldDelegate.sheets) || !mapEquals(cards, oldDelegate.cards);
}
