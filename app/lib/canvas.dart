import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'embeds/embed_images.dart';
import 'screens/paper_painter.dart';
import 'settings.dart';
import 'src/rust/api.dart';
import 'src/rust/scene.dart' as core;
import 'src/rust/stroke.dart';
import 'theme/brand.dart';

class TilePictures {
  final embeds = EmbedImages((id) => imageAssetBytes(assetId: id));
  double pixelRatio = 1;

  final Map<BigInt, ui.Picture> _pictures = {};
  ui.Picture? _floating;

  /// Applies to pictures recorded from here on; resend the meshes to redraw the others.
  HighlighterOverlap overlap = HighlighterOverlap.blend;

  /// Current viewport bounds in logical pixels, synced before [paint].
  ui.Size viewport = ui.Size.zero;

  /// The theme's desk color, shown behind page sheets.
  ui.Color deskColor = BrandTokens.light.desk;

  /// Physical page size in millimeters for fixed-page rulings.
  double pageWidthMm = 210.0;
  double pageHeightMm = 297.0;

  /// Decoded image assets keyed by Rust image asset ID.
  Map<int, ui.Image> assets = const {};

  bool _isFloatingDarkPaper(FrameOut frame) {
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      return paper != null && isDarkPaper(paper.paperColor);
    }
    if (frame.pages.isEmpty) return false;
    final idx = frame.activePageIndex.clamp(0, frame.pages.length - 1);
    return isDarkPaper(frame.pages[idx].paper.paperColor);
  }

  void _recordTileList(List<core.VisibleTile> tiles, {required bool darkPaper}) {
    for (final tile in tiles) {
      final mesh = tile.changedMesh;
      if (mesh == null) {
        continue;
      }
      final recorder = ui.PictureRecorder();
      drawMesh(
        ui.Canvas(recorder),
        mesh,
        styles: tile.changedStyles,
        overlap: overlap,
        darkPaper: darkPaper,
      );
      _pictures.remove(tile.id)?.dispose();
      _pictures[tile.id] = recorder.endRecording();
    }
  }

  void _paintTiles(ui.Canvas canvas, List<core.VisibleTile> tiles) {
    for (final tile in tiles) {
      final picture = _pictures[tile.id];
      if (picture == null) {
        continue;
      }
      _withTransform(canvas, tile.transform, () => canvas.drawPicture(picture));
    }
  }

  void _paintActive(
    ui.Canvas canvas,
    Mesh mesh,
    core.StyleRun? style,
    core.Transform? transform, {
    required bool darkPaper,
  }) {
    if (transform == null) return;
    _withTransform(
      canvas,
      transform,
      () => drawMesh(
        canvas,
        mesh,
        styles: style == null ? null : [style],
        overlap: overlap,
        darkPaper: darkPaper,
      ),
    );
  }

  void update(FrameOut frame) {
    final selection = frame.selection;
    if (selection == null || selection.pivot.isEmpty) {
      _floating?.dispose();
      _floating = null;
    } else if (selection.mesh case final mesh?) {
      final recorder = ui.PictureRecorder();
      drawMesh(
        ui.Canvas(recorder),
        mesh,
        styles: selection.styles,
        overlap: overlap,
        darkPaper: _isFloatingDarkPaper(frame),
      );
      _floating?.dispose();
      _floating = recorder.endRecording();
    }
    final visible = <BigInt>{
      for (final tile in frame.tiles) tile.id,
      for (final page in frame.pages)
        for (final tile in page.tiles) tile.id,
    };
    for (final id in _pictures.keys.toList()) {
      if (!visible.contains(id)) {
        _pictures.remove(id)!.dispose();
      }
    }
    if (frame.spaceKind == SpaceKind.infinite) {
      final dark = frame.infinitePaper != null && isDarkPaper(frame.infinitePaper!.paperColor);
      _recordTileList(frame.tiles, darkPaper: dark);
    } else {
      for (final page in frame.pages) {
        _recordTileList(page.tiles, darkPaper: isDarkPaper(page.paper.paperColor));
      }
    }
  }

  /// Paints [frame]. Without [selectionChrome] the selection box, outline and handles are left
  /// out but selected ink stays, which is what an export of the screen shows.
  void paint(ui.Canvas canvas, FrameOut frame, {bool selectionChrome = true}) {
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      final dark = paper != null && isDarkPaper(paper.paperColor);
      if (paper != null && viewport.width > 0 && viewport.height > 0) {
        paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
      }
      _paintEmbeds(canvas, frame.pinnedEmbeds);
      _paintTiles(canvas, frame.tiles);
      _paintActive(
        canvas,
        frame.activeMesh,
        frame.activeStyle,
        frame.activeTransform,
        darkPaper: dark,
      );
      if (frame.selection case final selection?) _paintSelection(canvas, selection, selectionChrome);
      return;
    }

    final viewportRect =
        viewport.width > 0 && viewport.height > 0 ? ui.Offset.zero & viewport : null;

    // Pass 1: neutral desk backdrop.
    if (viewportRect != null) {
      canvas.drawRect(viewportRect, ui.Paint()..color = deskColor);
    }

    // Pass 2: faint (~32%) ink overflow layer for pages that extend outside page edges.
    for (final page in frame.pages) {
      if (!page.hasOverflow && page.activeTransform == null) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      canvas.saveLayer(viewportRect, ui.Paint()..color = Colors.white.withValues(alpha: 0.32));
      _paintEmbeds(canvas, page.pinnedEmbeds);
      _paintTiles(canvas, page.tiles);
      _paintActive(
        canvas,
        page.activeMesh,
        page.activeStyle,
        page.activeTransform,
        darkPaper: dark,
      );
      canvas.restore();
    }

    // Pass 3: opaque clipped sheets with paper fill, rulings/image, 100% interior ink, and border.
    for (final page in frame.pages) {
      final r = page.rectScreen;
      if (r.length != 4) continue;
      final rect = ui.Rect.fromLTRB(r[0], r[1], r[2], r[3]);
      if (rect.isEmpty) continue;
      final dark = isDarkPaper(page.paper.paperColor);

      canvas.drawRect(rect.translate(0, 2.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.07));
      canvas.drawRect(rect.translate(0, 1.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.05));

      canvas.save();
      canvas.clipRect(rect);
      paintPagePaper(
        canvas,
        rect,
        page.paper,
        pageWidthMm: pageWidthMm,
        pageHeightMm: pageHeightMm,
        backgroundImage: page.paper.imageAssetId != null ? assets[page.paper.imageAssetId!] : null,
        cullRect: viewportRect,
      );
      _paintEmbeds(canvas, page.pinnedEmbeds);
      _paintTiles(canvas, page.tiles);
      _paintActive(
        canvas,
        page.activeMesh,
        page.activeStyle,
        page.activeTransform,
        darkPaper: dark,
      );
      canvas.restore();

      canvas.drawRect(
        rect,
        ui.Paint()
          ..color = pageEdgeColor(darkPaper: dark)
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 1.0,
      );
    }

    // Keep selection handles and floating drag unclipped above all sheets.
    if (frame.selection case final selection?) _paintSelection(canvas, selection, selectionChrome);
  }

  void _paintSelection(ui.Canvas canvas, SelectionOut selection, bool chrome) {
    final outline = selection.outline;
    if (chrome && outline.length >= 4) {
      final path = ui.Path()
        ..fillType = ui.PathFillType.evenOdd
        ..moveTo(outline[0], outline[1]);
      for (var i = 2; i + 1 < outline.length; i += 2) {
        path.lineTo(outline[i], outline[i + 1]);
      }
      path.close();
      canvas.drawPath(path, ui.Paint()..color = selectionColor.withValues(alpha: 0.05));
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
    if (!chrome) {
      canvas.restore();
      return;
    }
    final box = ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]);
    final top = ui.Offset(box.center.dx, box.top - selectionRotateHandle);
    _dashed(canvas, ui.Path()..addRect(box));
    if (!selection.hasEmbed) {
      canvas.drawLine(box.topCenter, top, ui.Paint()..color = selectionColor..strokeWidth = 1.5);
    }
    for (final corner in [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft]) {
      _handle(canvas, corner, 7, null);
    }
    _handle(canvas, box.center, 16, Icons.open_with);
    if (!selection.hasEmbed) _handle(canvas, top, 16, Icons.rotate_right);
    canvas.restore();
  }

  void _paintEmbeds(ui.Canvas canvas, List<EmbedFrame> frames) {
    for (final frame in frames) {
      final r = frame.rect;
      embeds.paint(canvas, ui.Rect.fromLTWH(r[0], r[1], r[2], r[3]), frame.assetId,
        damaged: frame.damaged, pixelRatio: pixelRatio);
    }
  }

  static void _dashed(ui.Canvas canvas, ui.Path path) {
    final dashes = ui.Path();
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 13) {
        dashes.addPath(metric.extractPath(d, math.min(d + 7, metric.length)), ui.Offset.zero);
      }
    }
    canvas.drawPath(dashes, ui.Paint()
      ..color = selectionColor
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.5);
  }

  static final _icons = <IconData, TextPainter>{};

  static void _handle(ui.Canvas canvas, ui.Offset at, double radius, IconData? icon) {
    canvas.drawCircle(at, radius, ui.Paint()..color = Colors.white);
    canvas.drawCircle(at, radius, ui.Paint()
      ..color = selectionColor
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 2);
    if (icon == null) return;
    final text = _icons.putIfAbsent(icon, () => TextPainter(
      text: TextSpan(text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: 18,
          color: selectionColor)),
      textDirection: TextDirection.ltr,
    )..layout());
    text.paint(canvas, at - ui.Offset(text.width / 2, text.height / 2));
  }

  void dispose() {
    embeds.dispose();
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
void paintHighlighter(
  ui.Canvas canvas,
  ui.Rect? bounds,
  int color,
  HighlighterOverlap overlap,
  void Function(ui.Paint paint) draw, {
  bool darkPaper = false,
}) {
  if (darkPaper) {
    final alpha = overlap == HighlighterOverlap.blend ? 96 : 112;
    canvas.saveLayer(
      bounds,
      ui.Paint()..color = ui.Color.fromARGB(alpha, 255, 255, 255),
    );
    draw(ui.Paint()..color = ui.Color(color));
    canvas.restore();
    return;
  }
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
void drawMesh(
  ui.Canvas canvas,
  Mesh mesh, {
  List<core.StyleRun>? styles,
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  bool darkPaper = false,
}) {
  final hasOutlines = mesh.outlineCounts.isNotEmpty;
  if (styles == null || styles.isEmpty) {
    final paint = ui.Paint()..color = const ui.Color(DrawingPresets.darkInk);
    if (hasOutlines) {
      _drawOutlines(canvas, mesh, 0, mesh.outlineCounts.length, 0, paint);
    } else {
      _drawIndices(canvas, mesh, mesh.indices, paint);
    }
    return;
  }
  for (final run in styles) {
    final useOutlines = hasOutlines && run.outlineCount > 0;
    final indices = useOutlines
        ? null
        : Uint32List.sublistView(mesh.indices, run.indexStart, run.indexStart + run.indexCount);
    void draw(ui.Paint paint) {
      if (useOutlines) {
        _drawOutlines(canvas, mesh, run.outlineStart, run.outlineCount, run.outlinePointStart, paint);
      } else {
        _drawIndices(canvas, mesh, indices!, paint);
      }
    }
    if (!run.isHighlighter) {
      draw(ui.Paint()..color = ui.Color(run.color));
      continue;
    }
    final b = run.bounds;
    paintHighlighter(
      canvas,
      ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]).inflate(1),
      run.color,
      overlap,
      draw,
      darkPaper: darkPaper,
    );
  }
}

void _drawOutlines(
  ui.Canvas canvas,
  Mesh mesh,
  int contourStart,
  int contourCount,
  int pointFloatStart,
  ui.Paint paint,
) {
  final points = mesh.outlinePoints;
  final counts = mesh.outlineCounts;
  final path = ui.Path()..fillType = ui.PathFillType.nonZero;
  var floatIdx = pointFloatStart;
  final contourEnd = math.min(contourStart + contourCount, counts.length);
  for (var c = contourStart; c < contourEnd; c++) {
    final n = counts[c];
    if (n < 3 || floatIdx + n * 2 > points.length) {
      floatIdx += n * 2;
      continue;
    }
    path.moveTo(points[floatIdx], points[floatIdx + 1]);
    for (var i = 1; i < n; i++) {
      final p = floatIdx + i * 2;
      path.lineTo(points[p], points[p + 1]);
    }
    path.close();
    floatIdx += n * 2;
  }
  canvas.drawPath(path, paint..isAntiAlias = true);
}

/// Draws triangles in chunks whose vertex range fits 16-bit indices, the only kind `Vertices` takes.
void _drawIndices(ui.Canvas canvas, Mesh mesh, Uint32List meshIndices, ui.Paint paint) {
  var start = 0;
  while (start + 3 <= meshIndices.length) {
    var low = meshIndices[start];
    var high = low;
    var end = start;
    while (end + 3 <= meshIndices.length) {
      var l = low, h = high;
      for (var corner = end; corner < end + 3; corner++) {
        final index = meshIndices[corner];
        if (index < l) l = index;
        if (index > h) h = index;
      }
      if (h - l >= 65535 && end > start) break;
      low = l;
      high = h;
      end += 3;
    }
    final indices = Uint16List(end - start);
    for (var i = 0; i < indices.length; i++) {
      indices[i] = meshIndices[start + i] - low;
    }
    final vertices = ui.Vertices.raw(ui.VertexMode.triangles,
      Float32List.sublistView(mesh.vertices, low * 2, (high + 1) * 2), indices: indices);
    canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
    vertices.dispose();
    start = end;
  }
}

class CanvasPainter extends CustomPainter {
  CanvasPainter(this.frame, this.pictures, {this.recording, this.onGoToEmbed, this.textDirection});

  final FrameOut frame;
  final TilePictures pictures;
  final ui.Picture? recording;
  final void Function(EmbedListItem)? onGoToEmbed;
  final ui.TextDirection? textDirection;

  @override
  SemanticsBuilderCallback? get semanticsBuilder {
    final onGoTo = onGoToEmbed;
    final direction = textDirection;
    if (onGoTo == null || direction == null) return null;
    return (size) {
      final frames = [...frame.pinnedEmbeds, for (final page in frame.pages) ...page.pinnedEmbeds];
      if (frames.isEmpty) return [];
      final items = {for (final item in listEmbeds()) item.id: item};
      final result = <CustomPainterSemantics>[];
      for (final embed in frames) {
        final item = items[embed.id];
        if (item == null) continue;
        final r = embed.rect;
        final rect = ui.Rect.fromLTWH(r[0], r[1], r[2], r[3]).intersect(ui.Offset.zero & size);
        if (rect.isEmpty) continue;
        final place = item.pageIndex == null ? 'on the canvas' : 'page ${item.pageIndex! + 1}';
        result.add(CustomPainterSemantics(
          rect: rect,
          properties: SemanticsProperties(
            image: true,
            label: 'Image, ${item.name}, pinned, $place',
            textDirection: direction,
            selected: embed.selected,
            onTap: () => onGoTo(item),
          ),
        ));
      }
      return result;
    };
  }

  @override
  void paint(ui.Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    if (recording case final picture?) {
      canvas.drawPicture(picture);
    } else {
      pictures.viewport = size;
      pictures.paint(canvas, frame);
    }
  }

  @override
  bool shouldRepaint(CanvasPainter oldDelegate) => true;
}
