import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'src/rust/api.dart';
import 'src/rust/scene.dart' as core;
import 'src/rust/stroke.dart';

class TilePictures {
  final Map<BigInt, ui.Picture> _pictures = {};

  void update(FrameOut frame) {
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
      drawMesh(ui.Canvas(recorder), mesh);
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
      _withTransform(canvas, transform, () => drawMesh(canvas, frame.activeMesh));
    }
  }

  void dispose() {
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

void drawMesh(ui.Canvas canvas, Mesh mesh) {
  if (mesh.indices.isEmpty) {
    return;
  }
  final paint = ui.Paint()..color = const ui.Color(0xff202020);
  if (mesh.vertices.length ~/ 2 <= 65535) {
    final vertices = ui.Vertices.raw(ui.VertexMode.triangles, mesh.vertices,
      indices: Uint16List.fromList(mesh.indices));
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

  for (var triangle = 0; triangle < mesh.indices.length; triangle += 3) {
    if (remap.length + 3 > 65535) {
      flush();
    }
    for (var corner = 0; corner < 3; corner++) {
      final source = mesh.indices[triangle + corner];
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
