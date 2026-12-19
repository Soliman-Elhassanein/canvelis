import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show selectionRotateHandle;
import 'package:canvelis/canvas/render/frame_presenter.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart' as core;
import 'package:canvelis/src/rust/stroke.dart';

enum LayerKind { desk, paper, image, ink, live, floating, chrome }

/// One thing a frame shows: an image by embed id, committed ink by tile id. Lifted tiles keep
/// their ink identity while they move with the selection.
class Layer {
  const Layer._(this.kind, [this.id]);

  static const desk = Layer._(LayerKind.desk);
  static const paper = Layer._(LayerKind.paper);
  static const live = Layer._(LayerKind.live);
  static const floating = Layer._(LayerKind.floating);
  static const chrome = Layer._(LayerKind.chrome);
  static Layer image(int embed) => Layer._(LayerKind.image, BigInt.from(embed));
  static Layer ink(BigInt tile) => Layer._(LayerKind.ink, tile);

  final LayerKind kind;
  final BigInt? id;

  @override
  bool operator ==(Object other) => other is Layer && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => id == null ? kind.name : '${kind.name}($id)';
}

/// A presenter that keeps each frame as shapes and answers what shows where, without pixels.
class AnalyticPresenter implements FramePresenter {
  @override
  ui.Size viewport = ui.Size.zero;

  @override
  HighlighterOverlap overlap = HighlighterOverlap.blend;

  /// The clip the last paint was given, in its coordinates, rounded out to whole device pixels.
  ui.Rect paintedClip = ui.Rect.largest;

  final _tiles = <BigInt, List<ui.Path>>{};
  List<(Layer, ui.Path)>? _floating;
  List<(Layer, ui.Path)> _shown = const [];
  bool _disposed = false;

  @override
  void update(FrameOut frame) {
    if (_disposed) throw StateError('a disposed presenter was given a frame');
    final selection = frame.selection;
    if (selection == null || selection.pivot.isEmpty) {
      _floating = null;
    } else if (selection.mesh case final mesh?) {
      _floating = [for (final piece in _pieces(mesh, selection.styles)) (Layer.floating, piece)];
    } else if (selection.lifted case final lifted?) {
      final pivot = _Affine.translate(-selection.pivot[0], -selection.pivot[1]);
      _floating = [
        for (final tile in lifted)
          for (final piece in _tiles.remove(tile.id) ?? const <ui.Path>[])
            (Layer.ink(tile.id), piece.transform((pivot * _Affine.of(tile.transform)).matrix)),
      ];
    }
    final visible = {
      for (final tile in frame.tiles) tile.id,
      for (final page in frame.pages)
        for (final tile in page.tiles) tile.id,
    };
    _tiles.removeWhere((id, _) => !visible.contains(id));
    for (final tile in [...frame.tiles, for (final page in frame.pages) ...page.tiles]) {
      if (tile.changedMesh case final mesh?) _tiles[tile.id] = _pieces(mesh, tile.changedStyles);
    }
  }

  @override
  void paint(ui.Canvas canvas, FrameOut frame, {bool selectionChrome = true, double? pixelRatio}) {
    if (_disposed) throw StateError('a disposed presenter was given a frame');
    paintedClip = canvas.getLocalClipBounds();
    final shown = <(Layer, ui.Path)>[];
    void add(Layer layer, ui.Path path, [ui.Rect? clip]) => shown.add((layer,
        clip == null ? path : ui.Path.combine(ui.PathOperation.intersect, path, ui.Path()..addRect(clip))));
    void content(List<EmbedFrame> images, List<core.VisibleTile> tiles, Mesh live, core.StyleRun? style,
        core.Transform? liveAt, [ui.Rect? clip]) {
      for (final image in images) {
        final r = image.rect;
        add(Layer.image(image.id), ui.Path()..addRect(ui.Rect.fromLTWH(r[0], r[1], r[2], r[3])), clip);
      }
      for (final tile in tiles) {
        for (final piece in _tiles[tile.id] ?? const <ui.Path>[]) {
          add(Layer.ink(tile.id), piece.transform(_Affine.of(tile.transform).matrix), clip);
        }
      }
      if (liveAt == null) return;
      for (final piece in _pieces(live, style == null ? null : [style])) {
        add(Layer.live, piece.transform(_Affine.of(liveAt).matrix), clip);
      }
    }

    final screen = ui.Offset.zero & viewport;
    if (frame.spaceKind == SpaceKind.infinite) {
      if (frame.infinitePaper != null && !viewport.isEmpty) add(Layer.paper, ui.Path()..addRect(screen));
      content(frame.pinnedEmbeds, frame.tiles, frame.activeMesh, frame.activeStyle, frame.activeTransform);
    } else {
      if (!viewport.isEmpty) add(Layer.desk, ui.Path()..addRect(screen));
      for (final page in frame.pages) {
        final r = page.rectScreen;
        if (r.length != 4) continue;
        final sheet = ui.Rect.fromLTRB(r[0], r[1], r[2], r[3]);
        if (sheet.isEmpty) continue;
        add(Layer.paper, ui.Path()..addRect(sheet));
        content(page.pinnedEmbeds, page.tiles, page.activeMesh, page.activeStyle, page.activeTransform, sheet);
      }
    }
    if (frame.selection case final selection?) _selection(add, selection, selectionChrome);
    _shown = shown;
  }

  void _selection(void Function(Layer, ui.Path) add, SelectionOut selection, bool chrome) {
    final outline = selection.outline;
    if (chrome && outline.length >= 4) {
      add(Layer.chrome, ui.Path()
        ..fillType = ui.PathFillType.evenOdd
        ..addPolygon([for (var i = 0; i + 1 < outline.length; i += 2) ui.Offset(outline[i], outline[i + 1])], true));
    }
    final b = selection.bounds;
    if (b.length != 4) return;
    if (selection.pivot case [final px, final py]) {
      final moved = selection.moved;
      final place = _Affine.translate(px + moved[0], py + moved[1]) *
          _Affine.rotate(selection.angle) *
          _Affine.scale(selection.scale);
      for (final (layer, piece) in _floating ?? const <(Layer, ui.Path)>[]) {
        add(layer, piece.transform(place.matrix));
      }
    }
    if (!chrome) return;
    final box = ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]);
    final top = ui.Offset(box.center.dx, box.top - selectionRotateHandle);
    add(Layer.chrome, ui.Path.combine(ui.PathOperation.difference,
        ui.Path()..addRect(box.inflate(0.75)), ui.Path()..addRect(box.deflate(0.75))));
    if (!selection.hasEmbed) {
      add(Layer.chrome, ui.Path()..addRect(ui.Rect.fromPoints(box.topCenter, top).inflate(0.75)));
    }
    for (final (at, radius) in [
      for (final corner in [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft]) (corner, 7.0),
      (box.center, 16.0),
      if (!selection.hasEmbed) (top, 16.0),
    ]) {
      add(Layer.chrome, ui.Path()..addOval(ui.Rect.fromCircle(center: at, radius: radius + 1)));
    }
  }

  /// The top layer at [point] in the last paint, or null where nothing was drawn.
  Layer? topAt(ui.Offset point) {
    for (final (layer, path) in _shown.reversed) {
      if (path.contains(point)) return layer;
    }
    return null;
  }

  /// Whether any part of [layer] inside [area] is left uncovered in the last paint.
  bool shows(Layer layer, ui.Rect area) {
    final rect = ui.Path()..addRect(area);
    for (var i = 0; i < _shown.length; i++) {
      if (_shown[i].$1 != layer) continue;
      var part = ui.Path.combine(ui.PathOperation.intersect, _shown[i].$2, rect);
      for (final (_, above) in _shown.skip(i + 1)) {
        part = ui.Path.combine(ui.PathOperation.difference, part, above);
      }
      if (!part.getBounds().isEmpty) return true;
    }
    return false;
  }

  @override
  void dispose() {
    _disposed = true;
    _tiles.clear();
    _floating = null;
    _shown = const [];
  }
}

/// The filled area of [mesh], one path per style run as the Flutter presenter draws it.
List<ui.Path> _pieces(Mesh mesh, List<core.StyleRun>? styles) {
  final outlines = mesh.outlineCounts.isNotEmpty;
  if (styles == null || styles.isEmpty) {
    return [outlines ? _outlines(mesh, 0, mesh.outlineCounts.length, 0) : _triangles(mesh, mesh.indices)];
  }
  return [
    for (final run in styles)
      outlines && run.outlineCount > 0
          ? _outlines(mesh, run.outlineStart, run.outlineCount, run.outlinePointStart)
          : _triangles(mesh, Uint32List.sublistView(mesh.indices, run.indexStart, run.indexStart + run.indexCount)),
  ];
}

ui.Path _outlines(Mesh mesh, int start, int count, int pointStart) {
  final points = mesh.outlinePoints;
  final path = ui.Path()..fillType = ui.PathFillType.nonZero;
  var at = pointStart;
  for (var c = start; c < math.min(start + count, mesh.outlineCounts.length); c++) {
    final n = mesh.outlineCounts[c];
    if (n >= 3 && at + n * 2 <= points.length) {
      path.addPolygon([for (var i = 0; i < n; i++) ui.Offset(points[at + i * 2], points[at + i * 2 + 1])], true);
    }
    at += n * 2;
  }
  return path;
}

/// Triangles all wound the same way, so the nonzero fill is their union like drawn vertices.
ui.Path _triangles(Mesh mesh, Uint32List indices) {
  final v = mesh.vertices;
  ui.Offset at(int i) => ui.Offset(v[indices[i] * 2], v[indices[i] * 2 + 1]);
  final path = ui.Path();
  for (var i = 0; i + 3 <= indices.length; i += 3) {
    final (a, b, c) = (at(i), at(i + 1), at(i + 2));
    final turn = (b.dx - a.dx) * (c.dy - a.dy) - (b.dy - a.dy) * (c.dx - a.dx);
    if (turn == 0) continue;
    path.addPolygon(turn > 0 ? [a, b, c] : [a, c, b], true);
  }
  return path;
}

/// A 2D affine map x' = a x + c y + e, y' = b x + d y + f.
class _Affine {
  const _Affine(this.a, this.b, this.c, this.d, this.e, this.f);

  _Affine.translate(double x, double y) : this(1, 0, 0, 1, x, y);
  _Affine.scale(double s) : this(s, 0, 0, s, 0, 0);
  factory _Affine.rotate(double angle) =>
      _Affine(math.cos(angle), math.sin(angle), -math.sin(angle), math.cos(angle), 0, 0);
  factory _Affine.of(core.Transform t) => _Affine(t.scale, 0, 0, t.scale, t.translateX, t.translateY);

  final double a, b, c, d, e, f;

  _Affine operator *(_Affine o) => _Affine(
        a * o.a + c * o.b,
        b * o.a + d * o.b,
        a * o.c + c * o.d,
        b * o.c + d * o.d,
        a * o.e + c * o.f + e,
        b * o.e + d * o.f + f,
      );

  Float64List get matrix => Float64List.fromList([a, b, 0, 0, c, d, 0, 0, 0, 0, 1, 0, e, f, 0, 1]);
}
