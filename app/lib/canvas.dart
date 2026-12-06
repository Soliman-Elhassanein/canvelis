import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/material.dart' show IconData, Icons;
import 'package:flutter/rendering.dart';

import 'settings.dart';
import 'src/rust/api.dart';
import 'src/rust/scene.dart' as core;
import 'src/rust/stroke.dart';

class TilePictures {
  final Map<BigInt, ui.Picture> _pictures = {};
  /// The dragged selection, recorded once when the core sends its mesh.
  ui.Picture? _floating;

  /// Applies to pictures recorded from here on; resend the meshes to redraw the others.
  HighlighterOverlap overlap = HighlighterOverlap.blend;

  void update(FrameOut frame) {
    final selection = frame.selection;
    if (selection == null || selection.pivot.isEmpty) {
      _floating?.dispose();
      _floating = null;
    } else if (selection.mesh case final mesh?) {
      final recorder = ui.PictureRecorder();
      drawMesh(ui.Canvas(recorder), mesh, styles: selection.styles, overlap: overlap);
      _floating?.dispose();
      _floating = recorder.endRecording();
    }
    final visible = frame.tiles.map((tile) => tile.id).toSet();
    for (final id in _pictures.keys.toList()) {
      if (!visible.contains(id)) {
        _pictures.remove(id)!.dispose();
      }
    }
    for (final tile in frame.tiles) {
      final mesh = tile.changedMesh;
      if (mesh == null) {
        continue;
      }
      final recorder = ui.PictureRecorder();
      drawMesh(ui.Canvas(recorder), mesh, styles: tile.changedStyles, overlap: overlap);
      _pictures.remove(tile.id)?.dispose();
      _pictures[tile.id] = recorder.endRecording();
    }
  }

  void paint(ui.Canvas canvas, FrameOut frame) {
    for (final tile in frame.tiles) {
      final picture = _pictures[tile.id];
      if (picture == null) {
        continue;
      }
      _withTransform(canvas, tile.transform, () => canvas.drawPicture(picture));
    }
    final transform = frame.activeTransform;
    if (transform != null) {
      final style = frame.activeStyle;
      _withTransform(canvas, transform,
        () => drawMesh(canvas, frame.activeMesh, styles: style == null ? null : [style], overlap: overlap));
    }
    if (frame.selection case final selection?) _paintSelection(canvas, selection);
  }

  void _paintSelection(ui.Canvas canvas, SelectionOut selection) {
    final outline = selection.outline;
    if (outline.length >= 4) {
      final path = ui.Path()..moveTo(outline[0], outline[1]);
      for (var i = 2; i + 1 < outline.length; i += 2) {
        path.lineTo(outline[i], outline[i + 1]);
      }
      path.close();
      canvas.drawPath(path, ui.Paint()..color = const ui.Color(0x0D3F51B5));
      _dashed(canvas, path);
    }
    final b = selection.bounds;
    if (b.length != 4) return;
    canvas.save();
    if (selection.pivot case [final px, final py]) {
      final moved = selection.moved;
      canvas.translate(px + moved[0], py + moved[1]);
      canvas.rotate(selection.angle);
      canvas.scale(selection.scale);
      if (_floating case final picture?) canvas.drawPicture(picture);
      canvas.translate(-px, -py);
    }
    final box = ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]);
    final top = ui.Offset(box.center.dx, box.top - selectionRotateHandle);
    _dashed(canvas, ui.Path()..addRect(box));
    canvas.drawLine(box.topCenter, top, ui.Paint()..color = selectionColor..strokeWidth = 1.5);
    for (final corner in [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft]) {
      _handle(canvas, corner, 7, null);
    }
    _handle(canvas, box.center, 16, Icons.open_with);
    _handle(canvas, top, 16, Icons.rotate_right);
    canvas.restore();
  }

  static void _dashed(ui.Canvas canvas, ui.Path path) {
    final paint = ui.Paint()
      ..color = selectionColor
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 13) {
        canvas.drawPath(metric.extractPath(d, math.min(d + 7, metric.length)), paint);
      }
    }
  }

  static void _handle(ui.Canvas canvas, ui.Offset at, double radius, IconData? icon) {
    canvas.drawCircle(at, radius, ui.Paint()..color = const ui.Color(0xFFFFFFFF));
    canvas.drawCircle(at, radius, ui.Paint()
      ..color = selectionColor
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 2);
    if (icon == null) return;
    final text = TextPainter(
      text: TextSpan(text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: 18,
          color: const ui.Color(0xFF283593))),
      textDirection: TextDirection.ltr,
    )..layout();
    text.paint(canvas, at - ui.Offset(text.width / 2, text.height / 2));
    text.dispose();
  }

  void dispose() {
    _floating?.dispose();
    _floating = null;
    for (final picture in _pictures.values) {
      picture.dispose();
    }
    _pictures.clear();
  }

  void _withTransform(ui.Canvas canvas, core.Transform transform, void Function() draw) {
    canvas.save();
    canvas.translate(transform.translateX, transform.translateY);
    canvas.scale(transform.scale);
    draw();
    canvas.restore();
  }
}

/// The app's selected-state indigo, used for the selection outline, box and handles.
const selectionColor = ui.Color(0xFF3F51B5);

/// How far above the selection box the rotate handle sits; the core's `ROTATE_HANDLE_PX`.
const selectionRotateHandle = 40.0;

/// The share of a highlighter's color that shows over white paper.
const highlighterStrength = 0.42;

/// The opaque color a highlighter shows over white paper. Painted inside a multiply layer, it
/// tints paper to this color and leaves dark ink dark.
ui.Color highlighterInk(int color) {
  int mix(int shift) => (255 - (255 - ((color >> shift) & 0xff)) * highlighterStrength).round();
  return ui.Color.fromARGB(255, mix(16), mix(8), mix(0));
}

/// Paints one highlighter stroke with `draw`. With [HighlighterOverlap.blend] the tint keeps
/// whichever is darker, itself or what is under it, so overlapping highlights of one color stay
/// even. With [HighlighterOverlap.darken] the stroke multiplies in one layer over `bounds`, so it
/// tints evenly where it overlaps itself but darkens other highlights.
void paintHighlighter(ui.Canvas canvas, ui.Rect? bounds, int color, HighlighterOverlap overlap,
    void Function(ui.Paint paint) draw) {
  final paint = ui.Paint()..color = highlighterInk(color);
  if (overlap == HighlighterOverlap.blend) {
    draw(paint..blendMode = ui.BlendMode.darken);
    return;
  }
  canvas.saveLayer(bounds, ui.Paint()..blendMode = ui.BlendMode.multiply);
  draw(paint);
  canvas.restore();
}

/// Paints `mesh` run by run. Without runs, it is all default dark ink.
void drawMesh(ui.Canvas canvas, Mesh mesh, {List<core.StyleRun>? styles,
    HighlighterOverlap overlap = HighlighterOverlap.blend}) {
  if (styles == null || styles.isEmpty) {
    _drawIndices(canvas, mesh, mesh.indices, ui.Paint()..color = const ui.Color(DrawingPresets.darkInk));
    return;
  }
  for (final run in styles) {
    final indices = Uint32List.sublistView(mesh.indices, run.indexStart, run.indexStart + run.indexCount);
    if (!run.isHighlighter) {
      _drawIndices(canvas, mesh, indices, ui.Paint()..color = ui.Color(run.color));
      continue;
    }
    final b = run.bounds;
    paintHighlighter(canvas, ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]).inflate(1), run.color, overlap,
      (paint) => _drawIndices(canvas, mesh, indices, paint));
  }
}

void _drawIndices(ui.Canvas canvas, Mesh mesh, Uint32List meshIndices, ui.Paint paint) {
  if (meshIndices.isEmpty) {
    return;
  }
  var low = meshIndices.first;
  var high = low;
  for (final index in meshIndices) {
    if (index < low) low = index;
    if (index > high) high = index;
  }
  if (high - low < 65535) {
    final indices = Uint16List(meshIndices.length);
    for (var i = 0; i < indices.length; i++) {
      indices[i] = meshIndices[i] - low;
    }
    final vertices = ui.Vertices.raw(ui.VertexMode.triangles,
      Float32List.sublistView(mesh.vertices, low * 2, (high + 1) * 2), indices: indices);
    canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
    vertices.dispose();
    return;
  }

  final remap = <int, int>{};
  final positions = <double>[];
  final indices = <int>[];
  void flush() {
    if (indices.isEmpty) {
      return;
    }
    final vertices = ui.Vertices.raw(ui.VertexMode.triangles,
      Float32List.fromList(positions), indices: Uint16List.fromList(indices));
    canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
    vertices.dispose();
    remap.clear();
    positions.clear();
    indices.clear();
  }

  for (var triangle = 0; triangle < meshIndices.length; triangle += 3) {
    if (remap.length + 3 > 65535) {
      flush();
    }
    for (var corner = 0; corner < 3; corner++) {
      final source = meshIndices[triangle + corner];
      final index = remap.putIfAbsent(source, () {
        final index = positions.length ~/ 2;
        positions.add(mesh.vertices[source * 2]);
        positions.add(mesh.vertices[source * 2 + 1]);
        return index;
      });
      indices.add(index);
    }
  }
  flush();
}

class CanvasPainter extends CustomPainter {
  CanvasPainter(this.frame, this.pictures, {this.recording});

  final FrameOut frame;
  final TilePictures pictures;
  final ui.Picture? recording;

  @override
  void paint(ui.Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    if (recording case final picture?) {
      canvas.drawPicture(picture);
    } else {
      pictures.paint(canvas, frame);
    }
  }

  @override
  bool shouldRepaint(CanvasPainter oldDelegate) => true;
}
