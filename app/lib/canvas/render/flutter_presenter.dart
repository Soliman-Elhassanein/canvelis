import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'embed_images.dart';
import 'frame_presenter.dart';
import 'paper_painter.dart';
import '../../settings.dart';
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../src/rust/stroke.dart';
import '../../theme/brand.dart';

class TilePictures implements FramePresenter, ScreenStyle {
  /// Draws pinned images from [embeds], which stay their owner's to dispose. Without them it
  /// makes a cache of its own and disposes it in [dispose].
  TilePictures({EmbedImages? embeds})
      : _ownsEmbeds = embeds == null,
        embeds = embeds ?? EmbedImages((id) => imageAssetBytes(assetId: id));

  final EmbedImages embeds;
  final bool _ownsEmbeds;
  @override
  double pixelRatio = 1;
  bool _disposed = false;

  final Map<BigInt, ui.Picture> _pictures = {};
  final Map<BigInt, int> _stamps = {};
  final Set<BigInt> _penOnly = {};
  final Map<BigInt, _PenInk> _penBounds = {};
  int _recorded = 0;
  ui.Picture? _floating;
  final List<ui.Picture> _lifted = [];
  ui.Image? _floatingImage;
  (double, ui.Size, double, double)? _floatingKey;
  (ui.Image, double, ui.Size)? _handoff;
  ui.Image? _still;
  _StillKey? _stillKey;
  _StillKey? _lastKey;
  ui.Image? _top;
  List<_Placed>? _topKey;

  /// Applies to pictures recorded from here on; resend the meshes to redraw the others.
  @override
  HighlighterOverlap overlap = HighlighterOverlap.blend;

  /// Current viewport bounds in logical pixels, synced before [paint].
  @override
  ui.Size viewport = ui.Size.zero;

  /// The theme's desk color, shown behind page sheets.
  @override
  ui.Color deskColor = BrandTokens.light.desk;

  /// Physical page size in millimeters for fixed-page rulings.
  @override
  double pageWidthMm = 210.0;
  @override
  double pageHeightMm = 297.0;

  /// Decoded image assets keyed by Rust image asset ID.
  @override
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
      ui.Rect? bounds;
      _drawMesh(
        ui.Canvas(recorder),
        mesh,
        onOutline: (rect) => bounds = bounds?.expandToInclude(rect) ?? rect,
        styles: tile.changedStyles,
        overlap: overlap,
        darkPaper: darkPaper,
      );
      _pictures.remove(tile.id)?.dispose();
      _pictures[tile.id] = recorder.endRecording();
      _stamps[tile.id] = ++_recorded;
      _penBounds.remove(tile.id);
      if (tile.changedStyles?.any((run) => run.isHighlighter) ?? false) {
        _penOnly.remove(tile.id);
      } else {
        _penOnly.add(tile.id);
        if (bounds != null && !(tile.changedStyles?.any((run) => run.outlineCount == 0) ?? false)) {
          _penBounds[tile.id] = (bounds: bounds!, contours: mesh.outlineCounts.length);
        }
      }
    }
  }

  void _paintTiles(ui.Canvas canvas, List<core.VisibleTile> tiles) {
    for (final tile in tiles) {
      final picture = _pictures[tile.id];
      if (picture == null) {
        continue;
      }
      if (_rasterizing) _tilesDrawnToImages++;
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

  @override
  void update(FrameOut frame) {
    _alive();
    final selection = frame.selection;
    if (selection == null || selection.pivot.isEmpty) {
      _dropFloating();
    } else if (selection.mesh case final mesh?) {
      final recorder = ui.PictureRecorder();
      drawMesh(
        ui.Canvas(recorder),
        mesh,
        styles: selection.styles,
        overlap: overlap,
        darkPaper: _isFloatingDarkPaper(frame),
      );
      _dropFloating();
      _floating = recorder.endRecording();
    } else if (selection.lifted case final lifted?) {
      _lift(lifted, selection.pivot);
    }
    final visible = <BigInt>{
      for (final tile in frame.tiles) tile.id,
      for (final page in frame.pages)
        for (final tile in page.tiles) tile.id,
    };
    for (final id in _pictures.keys.toList()) {
      if (!visible.contains(id)) {
        _pictures.remove(id)!.dispose();
        _stamps.remove(id);
        _penOnly.remove(id);
        _penBounds.remove(id);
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
  ///
  /// [pixelRatio] marks a paint of the screen at that many device pixels per logical pixel,
  /// with the canvas origin on a device pixel. A changing scale may reuse a complete pen image
  /// over the current paper. The first unchanged paint restores device-resolution ink.
  /// Omit [pixelRatio] for vector output at any point during navigation.
  @override
  void paint(ui.Canvas canvas, FrameOut frame, {bool selectionChrome = true, double? pixelRatio}) {
    _alive();
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      final dark = paper != null && isDarkPaper(paper.paperColor);
      void still(ui.Canvas canvas) {
        if (paper != null && viewport.width > 0 && viewport.height > 0) {
          paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
        }
        _paintEmbeds(canvas, frame.pinnedEmbeds);
        _paintTiles(canvas, frame.tiles);
      }
      final separate = frame.tiles.isNotEmpty && frame.tiles.every((tile) => _penBounds.containsKey(tile.id));
      if (pixelRatio != null && paper != null && !viewport.isEmpty && (separate || frame.pinnedEmbeds.isEmpty)) {
        if (separate) {
          paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
          _paintEmbeds(canvas, frame.pinnedEmbeds);
        }
        _paintStill(canvas, pixelRatio, _StillKey(
          (size: viewport, ratio: pixelRatio, overlap: overlap, paper: paper,
            pattern: separate ? null : frame.infinitePattern, inkOnly: separate),
          [for (final tile in frame.tiles) _placement(tile)],
        ), frame.tiles, separate ? (canvas) => _paintTiles(canvas, frame.tiles) : still,
          allowZoom: frame.selection == null && frame.activeMesh.indices.isEmpty &&
              frame.activeMesh.outlineCounts.isEmpty);
      } else {
        still(canvas);
      }
      _paintActive(
        canvas,
        frame.activeMesh,
        frame.activeStyle,
        frame.activeTransform,
        darkPaper: dark,
      );
      if (frame.selection case final selection?) {
        _paintSelection(canvas, selection, selectionChrome, pixelRatio: pixelRatio);
      }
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

  _Placed _placement(core.VisibleTile tile) =>
      (tile.id, tile.transform, _stamps[tile.id] ?? 0, _penBounds[tile.id]);

  int _zoomFrames = 0;

  @visibleForTesting
  int get debugZoomFrames => _zoomFrames;

  bool _paintZoom(ui.Canvas canvas, _StillKey kept, _StillKey next, double ratio,
      void Function(ui.Canvas) draw) {
    final top = _topKey;
    final count = kept.tiles.length + (top?.length ?? 0);
    if (!kept.view.inkOnly || kept.view != next.view ||
        next.tiles.length > count || next.same(_lastKey)) {
      return false;
    }
    _Placed source(int i) => i < kept.tiles.length ? kept.tiles[i] : top![i - kept.tiles.length];
    final first = next.tiles.first;
    final previous = _lastKey;
    if (previous != null && previous.tiles.isNotEmpty && previous.tiles.first.$1 == first.$1 &&
        previous.tiles.first.$2.scale == first.$2.scale) {
      return false;
    }
    var index = 0;
    while (index < count && source(index).$1 != first.$1) {
      index++;
    }
    if (index == count) return false;
    final anchor = source(index).$2;
    final scale = first.$2.scale / anchor.scale;
    if (!scale.isFinite || scale == 1 || scale <= 0) return false;
    ui.Offset origin(core.Transform t) => ui.Offset(t.translateX, t.translateY);
    final offset = origin(first.$2) - origin(anchor) * scale;
    if (!offset.isFinite) return false;
    final screen = ui.Offset.zero & viewport;
    final safe = screen.deflate(1 / ratio);
    var contours = 0;
    var captured = true;
    var visible = 0;
    for (var i = 0; i < count; i++) {
      final (id, from, stamp, ink) = source(i);
      if (ink == null) return false;
      final a = origin(from) + ink.bounds.topLeft * from.scale;
      final b = origin(from) + ink.bounds.bottomRight * from.scale;
      captured = captured && safe.contains(a) && safe.contains(b);
      final projected = ui.Rect.fromPoints(offset + a * scale, offset + b * scale);
      if (visible == next.tiles.length || next.tiles[visible].$1 != id) {
        if (projected.overlaps(screen.inflate((scale + 1) / ratio))) return false;
        continue;
      }
      final (_, to, version, _) = next.tiles[visible++];
      if (stamp != version || to.scale == from.scale) return false;
      final error = origin(to) - (offset + origin(from) * scale);
      final extent = ink.bounds.topLeft.distance + ink.bounds.bottomRight.distance;
      final maxError = (error.distance + extent * (from.scale * scale - to.scale).abs()) * ratio;
      if (!maxError.isFinite || maxError > 1 / 64) {
        captured = false;
      }
      contours += ink.contours;
    }
    if (visible != next.tiles.length) return false;
    if (!captured || contours < 256 || scale < 0.5 || scale > 5) {
      draw(canvas);
      return true;
    }
    _zoomFrames++;
    canvas.save();
    canvas.clipRect(screen, doAntiAlias: false);
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(scale / ratio);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
    canvas.drawImage(_still!, ui.Offset.zero, paint);
    if (_top case final image?) canvas.drawImage(image, ui.Offset.zero, paint);
    canvas.restore();
    return true;
  }

  ui.Offset? _capturedShift(_StillKey kept, _StillKey next, double ratio) {
    final top = _topKey;
    if (!kept.view.inkOnly || kept.view != next.view ||
        next.tiles.length < kept.tiles.length + (top?.length ?? 0)) {
      return null;
    }
    ui.Offset? shift;
    final safe = (ui.Offset.zero & viewport).deflate(1 / ratio);
    for (var i = 0; i < kept.tiles.length + (top?.length ?? 0); i++) {
      final (id, from, stamp, _) = i < kept.tiles.length ? kept.tiles[i] : top![i - kept.tiles.length];
      final (target, to, version, _) = next.tiles[i];
      final bounds = _penBounds[id]?.bounds;
      if (target != id || version != stamp || to.scale != from.scale || bounds == null) return null;
      final delta = ui.Offset(to.translateX - from.translateX, to.translateY - from.translateY) * ratio;
      if (!delta.isFinite) return null;
      shift ??= ui.Offset(delta.dx.roundToDouble(), delta.dy.roundToDouble());
      if ((delta - shift).distanceSquared > 1e-6) return null;
      final origin = ui.Offset(from.translateX, from.translateY);
      if (!safe.contains(origin + bounds.topLeft * from.scale) ||
          !safe.contains(origin + bounds.bottomRight * from.scale)) {
        return null;
      }
    }
    return shift;
  }

  void _paintStill(ui.Canvas canvas, double pixelRatio, _StillKey key, List<core.VisibleTile> tiles,
      void Function(ui.Canvas) draw, {required bool allowZoom}) {
    var kept = _stillKey;
    final fits = _fitsImage(viewport, pixelRatio);
    var reusable = fits && kept != null && _still != null && key.startsWith(kept);
    if (!reusable && fits && kept != null && _still != null) {
      if (allowZoom && _paintZoom(canvas, kept, key, pixelRatio, draw)) {
        _lastKey = key;
        return;
      }
      final shift = _capturedShift(kept, key, pixelRatio);
      if (shift != null) {
        final base = _still!;
        final top = _top;
        void shifted(ui.Canvas target) {
          target.save();
          target.clipRect(ui.Offset.zero & viewport, doAntiAlias: false);
          target.translate(shift.dx / pixelRatio, shift.dy / pixelRatio);
          _drawImage(target, base, pixelRatio);
          if (top != null) _drawImage(target, top, pixelRatio);
          target.restore();
        }
        final count = kept.tiles.length + (_topKey?.length ?? 0);
        if (count == tiles.length) {
          _lastKey = key;
          return shifted(canvas);
        }
        _still = _rasterize(viewport, pixelRatio, shifted);
        base.dispose();
        _dropTop();
        kept = _StillKey(key.view, key.tiles.sublist(0, count));
        _stillKey = kept;
        reusable = true;
      }
    }
    if (reusable && kept != null) {
      var rest = key.tiles.sublist(kept.tiles.length);
      if (rest.every((tile) => _penOnly.contains(tile.$1) || !_pictures.containsKey(tile.$1))) {
        final still = kept.tiles.isNotEmpty || key.same(_lastKey);
        _lastKey = key;
        final (top, below) = (_top, _topKey);
        if (still && top != null && below != null && rest.length > below.length &&
            listEquals(rest.sublist(0, below.length), below)) {
          final base = _still!;
          _still = _rasterize(viewport, pixelRatio, (canvas) {
            _drawImage(canvas, base, pixelRatio);
            _drawImage(canvas, top, pixelRatio);
          });
          base.dispose();
          _stillKey = _StillKey(key.view, key.tiles.sublist(0, kept.tiles.length + below.length));
          _dropTop();
          rest = rest.sublist(below.length);
        }
        final above = tiles.sublist(tiles.length - rest.length);
        if (!listEquals(rest, _topKey)) {
          _dropTop();
          if (rest.isNotEmpty && still) {
            _top = _rasterize(viewport, pixelRatio, (canvas) => _paintTiles(canvas, above));
            _topKey = rest;
          }
        }
        _drawImage(canvas, _still!, pixelRatio);
        if (_top case final top?) {
          _drawImage(canvas, top, pixelRatio);
        } else {
          _paintTiles(canvas, above);
        }
        return;
      }
    }
    _dropTop();
    if (!key.same(_stillKey)) {
      _still?.dispose();
      _still = null;
      _stillKey = null;
    }
    final settled = key.same(_lastKey) || key.keptTilesStillSince(_lastKey);
    _lastKey = key;
    if (_still == null && settled && fits) {
      _still = _rasterize(viewport, pixelRatio, draw);
      _stillKey = key;
    }
    final image = _still;
    if (image == null) return draw(canvas);
    _drawImage(canvas, image, pixelRatio);
  }

  void _drawImage(ui.Canvas canvas, ui.Image image, double pixelRatio) {
    canvas.save();
    canvas.scale(1 / pixelRatio);
    canvas.drawImage(image, ui.Offset.zero, ui.Paint());
    canvas.restore();
  }

  void _dropTop() {
    _top?.dispose();
    _top = null;
    _topKey = null;
  }

  void _lift(List<core.VisibleTile> tiles, Float32List pivot) {
    _dropFloating();
    final placed = [for (final tile in tiles) _placement(tile)];
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..translate(-pivot[0], -pivot[1]);
    for (final tile in tiles) {
      final picture = _pictures.remove(tile.id);
      _stamps.remove(tile.id);
      _penBounds.remove(tile.id);
      _penOnly.remove(tile.id);
      if (picture == null) continue;
      _lifted.add(picture);
      _withTransform(canvas, tile.transform, () => canvas.drawPicture(picture));
    }
    _floating = recorder.endRecording();
    final top = _top;
    final view = _lastKey?.view;
    if (top != null && view != null && listEquals(placed, _topKey) && _lifted.length == tiles.length) {
      _handoff = (top, view.ratio, view.size);
      _top = null;
      _topKey = null;
    }
  }

  static const _maxImageSide = 8192;
  static const _maxImagePixels = 1 << 24;

  static bool _fitsImage(ui.Size size, double pixelRatio) {
    final (width, height) = ((size.width * pixelRatio).ceil(), (size.height * pixelRatio).ceil());
    return width <= _maxImageSide && height <= _maxImageSide && width * height <= _maxImagePixels;
  }

  int _imagesMade = 0;

  /// How many offscreen images have been drawn.
  @visibleForTesting
  int get debugImagesMade => _imagesMade;

  int _tilesDrawnToImages = 0;
  bool _rasterizing = false;

  /// How many tile pictures have been drawn into offscreen images.
  @visibleForTesting
  int get debugTilesDrawnToImages => _tilesDrawnToImages;

  ui.Image _rasterize(ui.Size size, double pixelRatio, void Function(ui.Canvas) draw) {
    _imagesMade++;
    final recorder = ui.PictureRecorder();
    _rasterizing = true;
    draw(ui.Canvas(recorder)..scale(pixelRatio));
    _rasterizing = false;
    final picture = recorder.endRecording();
    final image = picture.toImageSync((size.width * pixelRatio).ceil(), (size.height * pixelRatio).ceil());
    picture.dispose();
    return image;
  }

  /// Bytes held by the offscreen images of the screen and of a moved selection.
  @visibleForTesting
  int get debugImageBytes => [_still, _top, _floatingImage, _handoff?.$1].fold(0, (sum, image) =>
    sum + (image == null ? 0 : image.width * image.height * 4));

  void _dropFloating() {
    _floating?.dispose();
    _floating = null;
    for (final picture in _lifted) {
      picture.dispose();
    }
    _lifted.clear();
    _handoff?.$1.dispose();
    _handoff = null;
    _floatingImage?.dispose();
    _floatingImage = null;
    _floatingKey = null;
  }

  bool _paintMovedImage(ui.Canvas canvas, SelectionOut selection, double pixelRatio, double px, double py) {
    final picture = _floating;
    final b = selection.bounds;
    if (picture == null || selection.scale != 1 || selection.angle != 0 || b.length != 4) return false;
    final box = ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]).inflate(2);
    if (!(ui.Offset.zero & viewport).contains(box.topLeft) ||
        !(ui.Offset.zero & viewport).contains(box.bottomRight)) {
      return false;
    }
    if (!_fitsImage(viewport, pixelRatio)) return false;
    final key = (pixelRatio, viewport, px, py);
    if (key != _floatingKey) {
      _floatingImage?.dispose();
      final handoff = _handoff;
      _handoff = null;
      if (handoff case (final image, final ratio, final size) when ratio == pixelRatio && size == viewport) {
        _floatingImage = image;
      } else {
        handoff?.$1.dispose();
        _floatingImage = _rasterize(viewport, pixelRatio, (canvas) {
          canvas.translate(px, py);
          canvas.drawPicture(picture);
        });
      }
      _floatingKey = key;
    }
    final image = _floatingImage!;
    final moved = selection.moved;
    canvas.save();
    canvas.scale(1 / pixelRatio);
    canvas.drawImage(image, ui.Offset((moved[0] * pixelRatio).roundToDouble(),
      (moved[1] * pixelRatio).roundToDouble()), ui.Paint());
    canvas.restore();
    return true;
  }

  void _paintSelection(ui.Canvas canvas, SelectionOut selection, bool chrome, {double? pixelRatio}) {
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
      final reused = pixelRatio != null && _paintMovedImage(canvas, selection, pixelRatio, px, py);
      canvas.translate(px + moved[0], py + moved[1]);
      canvas.rotate(selection.angle);
      canvas.scale(selection.scale);
      if (!reused) {
        if (_floating case final picture?) canvas.drawPicture(picture);
      }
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

  void _alive() {
    if (_disposed) throw StateError('a disposed presenter was given a frame');
  }

  @override
  void dispose() {
    _disposed = true;
    if (_ownsEmbeds) embeds.dispose();
    _dropFloating();
    _still?.dispose();
    _still = null;
    _stillKey = null;
    _lastKey = null;
    _dropTop();
    for (final picture in _pictures.values) {
      picture.dispose();
    }
    _pictures.clear();
    _stamps.clear();
    _penOnly.clear();
    _penBounds.clear();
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
}) => _drawMesh(canvas, mesh, styles: styles, overlap: overlap, darkPaper: darkPaper);

void _drawMesh(
  ui.Canvas canvas,
  Mesh mesh, {
  required List<core.StyleRun>? styles,
  required HighlighterOverlap overlap,
  required bool darkPaper,
  void Function(ui.Rect)? onOutline,
}) {
  final hasOutlines = mesh.outlineCounts.isNotEmpty;
  if (styles == null || styles.isEmpty) {
    final paint = ui.Paint()..color = const ui.Color(DrawingPresets.darkInk);
    if (hasOutlines) {
      _drawOutlines(canvas, mesh, 0, mesh.outlineCounts.length, 0, paint, onOutline);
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
        _drawOutlines(canvas, mesh, run.outlineStart, run.outlineCount, run.outlinePointStart, paint, onOutline);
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
  void Function(ui.Rect)? onOutline,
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
  onOutline?.call(path.getBounds());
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
  CanvasPainter(this.frame, this.presenter, {this.recording, this.onGoToEmbed, this.textDirection});

  final FrameOut frame;
  final FramePresenter presenter;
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
      presenter.viewport = size;
      presenter.paint(canvas, frame);
    }
  }

  @override
  bool shouldRepaint(CanvasPainter oldDelegate) => true;
}

typedef _PenInk = ({ui.Rect bounds, int contours});
typedef _Placed = (BigInt, core.Transform, int, _PenInk?);

class _StillKey {
  _StillKey(this.view, this.tiles);

  final ({ui.Size size, double ratio, HighlighterOverlap overlap, PaperSpecOut paper,
    core.InfinitePatternFrame? pattern, bool inkOnly}) view;
  final List<_Placed> tiles;

  bool same(_StillKey? other) => other != null && view == other.view && listEquals(tiles, other.tiles);

  bool startsWith(_StillKey other) =>
      view == other.view && tiles.length >= other.tiles.length &&
      listEquals(tiles.sublist(0, other.tiles.length), other.tiles);

  bool keptTilesStillSince(_StillKey? other) {
    if (other == null || view != other.view) return false;
    final before = {for (final (id, transform, stamp, _) in other.tiles) (id, stamp): transform};
    var shared = false;
    for (final (id, transform, stamp, _) in tiles) {
      final old = before[(id, stamp)];
      if (old == null) continue;
      if (old != transform) return false;
      shared = true;
    }
    return shared;
  }
}
