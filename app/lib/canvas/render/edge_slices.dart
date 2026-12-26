import 'dart:ui' as ui;

import '../../src/rust/api.dart' show InkMark;
import 'vello_texture.dart' show inkMoved;

typedef DrawEdge = bool Function(ui.Canvas canvas, ui.Rect part, ui.Offset nudge);

class EdgeSlices {
  static const _overlap = 2.0;

  final _slices = <({ui.Picture picture, ui.Rect rect, ui.Offset at, bool rendered})>[];
  InkMark? _anchor;
  Object? _look;
  ui.Rect _filled = ui.Rect.zero;
  ui.Rect _open = ui.Rect.zero;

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
    var at = moved == null ? ui.Offset.zero : ui.Offset((moved.x * ratio).roundToDouble(), (moved.y * ratio).roundToDouble());
    if (moved == null || !_within(_open.intersect(window.shift(-at)), hole.shift(-at))) {
      clear();
      _anchor = mark;
      _look = look;
      _filled = _open = ui.Rect.zero;
      moved = (scale: 1, x: 0, y: 0);
      at = ui.Offset.zero;
    }
    final view = window.shift(-at);
    final inner = ui.Rect.fromLTRB(
      hole.left + (hole.left > window.left ? _overlap : 0),
      hole.top + (hole.top > window.top ? _overlap : 0),
      hole.right - (hole.right < window.right ? _overlap : 0),
      hole.bottom - (hole.bottom < window.bottom ? _overlap : 0),
    ).shift(-at);
    final before = [
      for (final slice in _slices)
        if (slice.rect.intersect(view) case final rect)
          (picture: slice.picture, rect: rect, at: slice.at, rendered: slice.rendered),
    ];
    _slices.clear();
    for (final slice in before) {
      slice.rect.isEmpty ? slice.picture.dispose() : _slices.add(slice);
    }
    _open = _open.intersect(view);
    if (_open.isEmpty) _open = ui.Rect.zero;
    final nudge = at / ratio - ui.Offset(moved.x, moved.y);
    for (final band in _outside(view, _filled.intersect(view))) {
      final open = band.intersect(inner);
      if (!open.isEmpty) _open = _open.isEmpty ? open : _open.expandToInclude(open);
      for (final rect in _outside(band, open)) {
        final recorder = ui.PictureRecorder();
        final rendered = draw(ui.Canvas(recorder), _scaled(rect.shift(at), 1 / ratio), nudge);
        _slices.add((picture: recorder.endRecording(), rect: rect, at: at, rendered: rendered));
      }
    }
    _filled = view;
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

  static bool _within(ui.Rect part, ui.Rect whole) => part.isEmpty || whole.expandToInclude(part) == whole;

  static Iterable<ui.Rect> _outside(ui.Rect part, ui.Rect hole) => hole.isEmpty
      ? [part]
      : [
          ui.Rect.fromLTRB(part.left, part.top, part.right, hole.top),
          ui.Rect.fromLTRB(part.left, hole.bottom, part.right, part.bottom),
          ui.Rect.fromLTRB(part.left, hole.top, hole.left, hole.bottom),
          ui.Rect.fromLTRB(hole.right, hole.top, part.right, hole.bottom),
        ].where((rect) => !rect.isEmpty);
}
