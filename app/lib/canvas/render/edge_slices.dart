import 'dart:ui' as ui;

import '../../src/rust/api.dart' show InkMark;
import 'vello_texture.dart' show inkMoved;

typedef DrawEdge = bool Function(ui.Canvas canvas, ui.Rect part, ui.Offset nudge);

class EdgeSlices {
  static const _overlap = 2.0;

  final _slices = <({ui.Picture picture, ui.Rect rect, ui.Offset at, bool rendered})>[];
  InkMark? _anchor;
  Object? _look;

  void clear() {
    for (final slice in _slices) {
      slice.picture.dispose();
    }
    _slices.clear();
    _anchor = null;
  }

  bool paint(
    ui.Canvas canvas, {
    required InkMark? mark,
    required ui.Rect kept,
    required ui.Size viewport,
    required double ratio,
    required Object look,
    required DrawEdge draw,
  }) {
    final window = _whole(ui.Offset.zero & viewport, ratio), hole = _whole(kept, ratio);
    var moved = inkMoved(_anchor, mark);
    if (_look != look || moved?.scale != 1) moved = null;
    if (moved == null) {
      clear();
      _anchor = mark;
      _look = look;
      moved = (scale: 1, x: 0, y: 0);
    }
    final at = ui.Offset((moved.x * ratio).roundToDouble(), (moved.y * ratio).roundToDouble());
    final view = window.shift(-at);
    final inner = ui.Rect.fromLTRB(
      hole.left + (hole.left > window.left ? _overlap : 0),
      hole.top + (hole.top > window.top ? _overlap : 0),
      hole.right - (hole.right < window.right ? _overlap : 0),
      hole.bottom - (hole.bottom < window.bottom ? _overlap : 0),
    ).shift(-at);
    _slices.removeWhere((slice) {
      final gone = !slice.rect.overlaps(view) || inner.expandToInclude(slice.rect) == inner;
      if (gone) slice.picture.dispose();
      return gone;
    });
    var bare = _outside(view, inner);
    for (final slice in _slices) {
      bare = [for (final part in bare) ..._outside(part, slice.rect)];
    }
    final nudge = at / ratio - ui.Offset(moved.x, moved.y);
    for (final rect in _joined(bare)) {
      final recorder = ui.PictureRecorder();
      final rendered = draw(ui.Canvas(recorder), _scaled(rect.shift(at), 1 / ratio), nudge);
      _slices.add((picture: recorder.endRecording(), rect: rect, at: at, rendered: rendered));
    }
    canvas
      ..save()
      ..clipRect(kept, clipOp: ui.ClipOp.difference, doAntiAlias: false);
    for (final slice in _slices) {
      final by = (at - slice.at) / ratio;
      canvas
        ..save()
        ..clipRect(_scaled(slice.rect.shift(at), 1 / ratio), doAntiAlias: false)
        ..translate(by.dx, by.dy)
        ..drawPicture(slice.picture)
        ..restore();
    }
    canvas.restore();
    return _slices.any((slice) => slice.rendered);
  }

  static ui.Rect _scaled(ui.Rect rect, double by) =>
      ui.Rect.fromLTRB(rect.left * by, rect.top * by, rect.right * by, rect.bottom * by);

  static ui.Rect _whole(ui.Rect rect, double ratio) => ui.Rect.fromLTRB((rect.left * ratio).roundToDouble(),
      (rect.top * ratio).roundToDouble(), (rect.right * ratio).roundToDouble(), (rect.bottom * ratio).roundToDouble());

  static List<ui.Rect> _joined(List<ui.Rect> parts) {
    final joined = <ui.Rect>[];
    for (var part in parts) {
      for (var i = 0; i < joined.length; i++) {
        final other = joined[i];
        final stacked = part.left == other.left && part.right == other.right &&
            (part.top == other.bottom || part.bottom == other.top);
        final beside = part.top == other.top && part.bottom == other.bottom &&
            (part.left == other.right || part.right == other.left);
        if (!stacked && !beside) continue;
        part = part.expandToInclude(other);
        joined.removeAt(i);
        i = -1;
      }
      joined.add(part);
    }
    return joined;
  }

  static List<ui.Rect> _outside(ui.Rect part, ui.Rect cover) {
    final hole = cover.intersect(part);
    if (hole.isEmpty) return [part];
    return [
      ui.Rect.fromLTRB(part.left, part.top, part.right, hole.top),
      ui.Rect.fromLTRB(part.left, hole.bottom, part.right, part.bottom),
      ui.Rect.fromLTRB(part.left, hole.top, hole.left, hole.bottom),
      ui.Rect.fromLTRB(hole.right, hole.top, part.right, hole.bottom),
    ].where((rect) => !rect.isEmpty).toList();
  }
}
