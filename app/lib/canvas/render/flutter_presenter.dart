import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'embed_images.dart';
import 'frame_presenter.dart';
import 'highlighter.dart';
import 'paper_painter.dart';
import 'vello_compose.dart';
import 'vello_tiles.dart';
import '../../settings.dart';
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../src/rust/stroke.dart';
import '../../theme/brand.dart';

export 'highlighter.dart' show highlighterInk, highlighterStrength;

enum InkPresentationPath {
  gpuDirect,
  gpuReadback,
  cpuReadback,
  cachedFallback,
  vectorFallback,
  mixed,
  unknown,
}

enum CompositionPresentationPath {
  velloComposed,
  flutterPaper,
  unknown,
}

class TilePictures implements FramePresenter, ScreenStyle, LayeredPresenter, InkPathReporter {
  TilePictures({EmbedImages? embeds, this.vello, this.composer, this.onRetainedAcks})
      : _ownsEmbeds = embeds == null,
        embeds = embeds ?? EmbedImages((id) => imageAssetBytes(assetId: id)) {
    if (onRetainedAcks != null) {
      vello?.onRetainedLost = _onVelloRetainedLost;
    }
  }

  final VelloTiles? vello;
  final VelloComposer? composer;
  final void Function(List<RetainedTileAck>)? onRetainedAcks;
  final EmbedImages embeds;
  final bool _ownsEmbeds;
  @override
  double pixelRatio = 1;
  bool _disposed = false;

  final Map<BigInt, _SharedPicture> _pictures = {};
  final _above = <void Function(ui.Canvas)>[];

  @override
  bool get leftAbove => _above.isNotEmpty;

  @override
  void paintAbove(ui.Canvas canvas) {
    for (final paint in _above) {
      paint(canvas);
    }
    if (_lastInkPath != InkPresentationPath.unknown) _recordInkPath(hasInk: true);
  }
  final Map<BigInt, int> _stamps = {};
  final Set<BigInt> _penOnly = {};
  final Map<BigInt, _PenInk> _penBounds = {};
  final Map<BigInt, ({BigInt generation, bool darkPaper, HighlighterOverlap overlap})> _retained = {};
  final Map<BigInt, BigInt> _lastAcked = {};
  bool _retainedDirty = false;
  int _recorded = 0;
  int _picturesRecorded = 0;
  int _liftedReused = 0;
  int _clonedReused = 0;
  int _stillCacheHits = 0;
  int _lastChangedMeshTiles = 0;
  bool _lastSelectionDropped = false;
  ui.Picture? _floating;
  final Map<BigInt, ({_SharedPicture picture, int? stamp, bool penOnly, _PenInk? penBounds, ({BigInt generation, bool darkPaper, HighlighterOverlap overlap})? retained})> _lifted = {};

  @visibleForTesting
  int get debugPicturesRecorded => _picturesRecorded;

  @visibleForTesting
  int get debugLiftedReused => _liftedReused;

  @visibleForTesting
  int get debugClonedReused => _clonedReused;

  @visibleForTesting
  int get debugStillCacheHits => _stillCacheHits;

  @visibleForTesting
  int get debugLastChangedMeshTiles => _lastChangedMeshTiles;

  @visibleForTesting
  bool get debugLastSelectionDropped => _lastSelectionDropped;

  @visibleForTesting
  int get debugRetainedCount => _retained.length;

  @visibleForTesting
  int get debugPicturesCount => _pictures.length;

  List<core.VisibleTile>? _pieces;
  ui.Image? _floatingImage;
  ({
    double ratio,
    ui.Size size,
    double px,
    double py,
    HighlighterOverlap overlap,
    bool darkPaper,
  })? _floatingKey;
  ({
    ui.Image image,
    double ratio,
    ui.Size size,
    HighlighterOverlap overlap,
    bool darkPaper,
  })? _handoff;
  ({
    List<_Placed> placed,
    double px,
    double py,
    HighlighterOverlap overlap,
    bool darkPaper,
  })? _liftedPlaced;
  ({
    ui.Image image,
    double ratio,
    ui.Size size,
    HighlighterOverlap overlap,
    bool darkPaper,
    List<_Placed> placed,
  })? _releaseHandoff;
  ui.Image? _still;
  _StillKey? _stillKey;
  _StillKey? _lastKey;
  static const _maxStillCacheEntries = 4;
  static const _maxStillCacheBytes = 64 << 20;
  final List<({ui.Image image, _StillKey key, int bytes})> _stillCache = [];
  int _stillCacheBytes = 0;
  ui.Image? _top;
  ui.Offset _topOffset = ui.Offset.zero;
  List<_Placed>? _topKey;
  InkPresentationPath _lastInkPath = InkPresentationPath.unknown;
  CompositionPresentationPath _lastCompositionPath = CompositionPresentationPath.unknown;
  bool _usedCachedStill = false;
  bool _drewVectorInk = false;

  InkPresentationPath get lastInkPath => _lastInkPath;

  @override
  String get lastInkPathName => _lastInkPath.name;

  CompositionPresentationPath get lastCompositionPath => _lastCompositionPath;

  HighlighterOverlap _overlap = HighlighterOverlap.blend;

  HighlighterOverlap get overlap => _overlap;

  @override
  set overlap(HighlighterOverlap value) {
    if (_overlap == value) return;
    _overlap = value;
    _retainedDirty = true;
    _syncRetainedAcks();
  }

  /// Current viewport bounds in logical pixels, synced before [paint].
  ui.Size get viewport => _viewport;
  @override
  set viewport(ui.Size size) {
    _viewport = size;
    vello?.viewport = size;
  }

  ui.Size _viewport = ui.Size.zero;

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
        final srcId = tile.clonedFrom;
        final gen = tile.contentGeneration;
        if (srcId != null && gen != null && onRetainedAcks != null) {
          final srcPic = _pictures[srcId];
          final srcMeta = _retained[srcId];
          if (srcPic != null &&
              srcMeta != null &&
              srcMeta.darkPaper == darkPaper &&
              srcMeta.overlap == _overlap) {
            _pictures.remove(tile.id)?.release();
            _pictures[tile.id] = srcPic.retain();
            _stamps[tile.id] = ++_recorded;
            _retained[tile.id] = (generation: gen, darkPaper: darkPaper, overlap: _overlap);
            _retainedDirty = true;
            _clonedReused++;
            if (_penOnly.contains(srcId)) {
              _penOnly.add(tile.id);
            } else {
              _penOnly.remove(tile.id);
            }
            if (_penBounds[srcId] case final penBounds?) {
              _penBounds[tile.id] = penBounds;
            } else {
              _penBounds.remove(tile.id);
            }
          }
        }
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
      _pictures.remove(tile.id)?.release();
      _pictures[tile.id] = _SharedPicture(recorder.endRecording());
      _stamps[tile.id] = ++_recorded;
      _picturesRecorded++;
      if (tile.contentGeneration case final gen?) {
        _retained[tile.id] = (generation: gen, darkPaper: darkPaper, overlap: _overlap);
      } else {
        _retained.remove(tile.id);
      }
      _retainedDirty = true;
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

  void _restoreRetainedLifted(FrameOut frame) {
    if (onRetainedAcks == null || _lifted.isEmpty) return;
    void restoreFrom(List<core.VisibleTile> tiles, {required bool darkPaper}) {
      for (final tile in tiles) {
        if (tile.changedMesh != null) continue;
        final gen = tile.contentGeneration;
        if (gen == null) continue;
        final saved = _lifted[tile.id];
        final meta = saved?.retained;
        if (saved == null || meta == null) continue;
        if (meta.generation != gen || meta.darkPaper != darkPaper || meta.overlap != _overlap) continue;
        _lifted.remove(tile.id);
        _pictures.remove(tile.id)?.release();
        _pictures[tile.id] = saved.picture;
        if (saved.stamp case final stamp?) {
          _stamps[tile.id] = stamp;
        }
        _retained[tile.id] = meta;
        _retainedDirty = true;
        _liftedReused++;
        if (saved.penOnly) {
          _penOnly.add(tile.id);
        } else {
          _penOnly.remove(tile.id);
        }
        if (saved.penBounds case final penBounds?) {
          _penBounds[tile.id] = penBounds;
        } else {
          _penBounds.remove(tile.id);
        }
      }
    }
    if (frame.spaceKind == SpaceKind.infinite) {
      final dark = frame.infinitePaper != null && isDarkPaper(frame.infinitePaper!.paperColor);
      restoreFrom(frame.tiles, darkPaper: dark);
    } else {
      for (final page in frame.pages) {
        restoreFrom(page.tiles, darkPaper: isDarkPaper(page.paper.paperColor));
      }
    }
  }

  void _onVelloRetainedLost() {
    if (_disposed) return;
    _retainedDirty = true;
    _syncRetainedAcks();
  }

  void _syncRetainedAcks() {
    final cb = onRetainedAcks;
    if (cb == null || !_retainedDirty) return;
    _retainedDirty = false;
    final current = <BigInt, BigInt>{};
    final v = vello;
    for (final entry in _retained.entries) {
      final meta = entry.value;
      if (meta.overlap == _overlap &&
          (v == null || v.hasRetainedInk(entry.key, overlap: _overlap, darkPaper: meta.darkPaper))) {
        current[entry.key] = meta.generation;
      }
    }
    for (final entry in _lifted.entries) {
      final meta = entry.value.retained;
      if (meta != null &&
          meta.overlap == _overlap &&
          (v == null || v.hasRetainedInk(entry.key, overlap: _overlap, darkPaper: meta.darkPaper))) {
        current[entry.key] = meta.generation;
      }
    }
    if (current.length == _lastAcked.length &&
        current.entries.every((e) => _lastAcked[e.key] == e.value)) {
      return;
    }
    _lastAcked
      ..clear()
      ..addAll(current);
    cb([
      for (final entry in current.entries)
        RetainedTileAck(id: entry.key, generation: entry.value),
    ]);
  }

  void _paintTiles(ui.Canvas canvas, List<core.VisibleTile> tiles, {double? ratio, bool interim = false}) {
    for (final tile in tiles) {
      final picture = _pictures[tile.id];
      if (picture == null) {
        continue;
      }
      if (canvas is VelloCanvas) {
        final ink = vello?.inkOf(tile.id);
        if (ink == null) {
          canvas.refused ??= 'ink Vello cannot draw';
          return;
        }
        _withTransform(canvas, tile.transform, () => canvas.drawInk(ink));
        continue;
      }
      if (_rasterizing) _tilesDrawnToImages++;
      _withTransform(canvas, tile.transform, () {
        if (ratio != null && vello?.paint(canvas, tile, ratio, interim: interim) == true) return;
        _drewVectorInk = true;
        canvas.drawPicture(picture.picture);
      });
    }
  }

  void _paintActive(
    ui.Canvas canvas,
    Mesh mesh,
    core.StyleRun? style,
    core.Transform? transform, {
    required bool darkPaper,
    double? ratio,
  }) {
    if (transform == null) return;
    if (canvas is VelloCanvas) {
      canvas.refused ??= 'live stroke';
      return;
    }
    _withTransform(canvas, transform, () {
      final live = core.VisibleTile(id: VelloTiles.liveId, transform: transform, bounds: _noBounds);
      if (ratio != null && vello?.paint(canvas, live, ratio) == true) return;
      if (mesh.indices.isNotEmpty || mesh.outlineCounts.isNotEmpty) _drewVectorInk = true;
      drawMesh(
        canvas,
        mesh,
        styles: style == null ? null : [style],
        overlap: overlap,
        darkPaper: darkPaper,
      );
    });
  }

  static final _noBounds = Float32List(4);
  static const _identity = core.Transform(scale: 1, translateX: 0, translateY: 0);

  void _updateVello(VelloTiles vello, FrameOut frame) {
    final tiles = <core.VisibleTile>[];
    final dark = <BigInt>{};
    void live(Mesh mesh, core.StyleRun? style, core.Transform? transform, bool darkPaper) {
      if (transform == null || (mesh.indices.isEmpty && mesh.outlineCounts.isEmpty)) return;
      tiles.add(core.VisibleTile(id: VelloTiles.liveId, transform: transform, changedMesh: mesh,
          changedStyles: style == null ? null : [style], bounds: _noBounds));
      if (darkPaper) dark.add(VelloTiles.liveId);
    }

    if (frame.spaceKind == SpaceKind.infinite) {
      final darkPaper = frame.infinitePaper != null && isDarkPaper(frame.infinitePaper!.paperColor);
      tiles.addAll(frame.tiles);
      if (darkPaper) dark.addAll([for (final tile in frame.tiles) tile.id]);
      live(frame.activeMesh, frame.activeStyle, frame.activeTransform, darkPaper);
    } else {
      for (final page in frame.pages) {
        tiles.addAll(page.tiles);
        if (isDarkPaper(page.paper.paperColor)) dark.addAll([for (final tile in page.tiles) tile.id]);
      }
      for (final page in frame.pages) {
        if (page.activeTransform == null) continue;
        live(page.activeMesh, page.activeStyle, page.activeTransform, isDarkPaper(page.paper.paperColor));
        break;
      }
    }
    vello.update(tiles, pixelRatio, style: VelloStyle(overlap: overlap, darkPaper: dark));
  }

  @override
  void update(FrameOut frame) {
    _alive();
    _lastInkPath = InkPresentationPath.unknown;
    _lastCompositionPath = CompositionPresentationPath.unknown;
    _lastChangedMeshTiles = 0;
    for (final tile in frame.tiles) {
      if (tile.changedMesh != null) _lastChangedMeshTiles++;
    }
    for (final page in frame.pages) {
      for (final tile in page.tiles) {
        if (tile.changedMesh != null) _lastChangedMeshTiles++;
      }
    }
    final selection = frame.selection;
    _lastSelectionDropped = selection == null || selection.pivot.isEmpty;
    if (selection == null || selection.pivot.isEmpty) {
      _clearReleaseHandoff();
      if (_floatingImage case final img?) {
        if (_floatingKey case final fk?) {
          if (_liftedPlaced case final lifted?
              when lifted.placed.isNotEmpty &&
                  fk.px == lifted.px &&
                  fk.py == lifted.py &&
                  fk.overlap == lifted.overlap &&
                  fk.darkPaper == lifted.darkPaper) {
            _releaseHandoff = (
              image: img,
              ratio: fk.ratio,
              size: fk.size,
              overlap: fk.overlap,
              darkPaper: fk.darkPaper,
              placed: lifted.placed,
            );
            _floatingImage = null;
            _floatingKey = null;
          }
        }
      }
      _restoreRetainedLifted(frame);
      _dropFloating();
    } else if (selection.mesh case final mesh?) {
      _clearReleaseHandoff();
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
      _pieces = [core.VisibleTile(id: VelloTiles.floatingId, transform: _identity, changedMesh: mesh,
          changedStyles: selection.styles, bounds: _noBounds)];
    } else if (selection.lifted case final lifted?) {
      _clearReleaseHandoff();
      _lift(lifted, selection.pivot, darkPaper: _isFloatingDarkPaper(frame));
    }
    composer?.writing = frame.activeTransform != null || frame.pages.any((page) => page.activeTransform != null);
    if (vello case final vello?) {
      final pieces = _pieces;
      if (selection != null && selection.hasInk && selection.bounds.length == 4) vello.prepareFloating();
      vello.floating = pieces == null || selection == null || selection.pivot.length != 2 || selection.moved.length != 2
          ? null
          : VelloFloating(pieces,
              at: ui.Offset(selection.pivot[0] + selection.moved[0], selection.pivot[1] + selection.moved[1]),
              angle: selection.angle, scale: selection.scale,
              box: selection.bounds.length == 4
                  ? ui.Rect.fromLTRB(selection.bounds[0], selection.bounds[1], selection.bounds[2], selection.bounds[3])
                      .shift(ui.Offset(-selection.pivot[0], -selection.pivot[1]))
                  : ui.Rect.zero);
      _updateVello(vello, frame);
      if (pieces != null && pieces.any((piece) => piece.changedMesh != null)) {
        _pieces = [
          for (final piece in pieces) core.VisibleTile(id: piece.id, transform: piece.transform, bounds: piece.bounds),
        ];
      }
    }
    var samePictures = frame.pages.isEmpty && _pictures.length == frame.tiles.length;
    if (samePictures) {
      for (final tile in frame.tiles) {
        if (!_pictures.containsKey(tile.id)) {
          samePictures = false;
          break;
        }
      }
    }
    if (!samePictures) {
      final visible = <BigInt>{
        for (final tile in frame.tiles) tile.id,
        for (final page in frame.pages)
          for (final tile in page.tiles) tile.id,
      };
      for (final id in _pictures.keys.toList()) {
        if (!visible.contains(id)) {
          _pictures.remove(id)!.release();
          _stamps.remove(id);
          _penOnly.remove(id);
          _penBounds.remove(id);
          if (_retained.remove(id) != null) _retainedDirty = true;
        }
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
    _syncRetainedAcks();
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
    _above.clear();
    _usedCachedStill = false;
    _drewVectorInk = false;
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      final dark = paper != null && isDarkPaper(paper.paperColor);
      void still(ui.Canvas canvas, {bool interim = false}) {
        if (paper != null && viewport.width > 0 && viewport.height > 0) {
          paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
        }
        _paintEmbeds(canvas, frame.pinnedEmbeds);
        _paintTiles(canvas, frame.tiles, ratio: pixelRatio, interim: interim);
      }
      final separate = frame.tiles.isNotEmpty && frame.tiles.every((tile) => _penBounds.containsKey(tile.id));
      final composed = pixelRatio != null && paper != null && _composed(canvas, pixelRatio, (canvas) {
        paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
        _paintEmbeds(canvas, frame.pinnedEmbeds);
      });
      _lastCompositionPath = composed
          ? CompositionPresentationPath.velloComposed
          : CompositionPresentationPath.flutterPaper;
      if (pixelRatio != null && _velloCovers(frame.tiles, pixelRatio)) {
        if (!composed) {
          if (paper != null && viewport.width > 0 && viewport.height > 0) {
            paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
          }
          _paintEmbeds(canvas, frame.pinnedEmbeds);
        }
        _paintTiles(canvas, frame.tiles, ratio: pixelRatio, interim: vello!.moving);
      } else if (pixelRatio != null && paper != null && !viewport.isEmpty &&
          (separate || frame.pinnedEmbeds.isEmpty)) {
        if (!composed && separate) {
          paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
          _paintEmbeds(canvas, frame.pinnedEmbeds);
        }
        _paintStill(canvas, pixelRatio, _StillKey(
          (size: viewport, ratio: pixelRatio, overlap: overlap, paper: paper,
            pattern: separate ? null : frame.infinitePattern, inkOnly: separate),
          [for (final tile in frame.tiles) _placement(tile)],
        ), frame.tiles, separate ? (canvas) => _paintTiles(canvas, frame.tiles, ratio: pixelRatio) : still,
          allowZoom: frame.selection == null && frame.activeMesh.indices.isEmpty &&
              frame.activeMesh.outlineCounts.isEmpty);
      } else if (composed) {
        _paintTiles(canvas, frame.tiles, ratio: pixelRatio, interim: vello?.moving ?? false);
      } else {
        still(canvas);
      }
      void active(ui.Canvas canvas) => _paintActive(
            canvas,
            frame.activeMesh,
            frame.activeStyle,
            frame.activeTransform,
            darkPaper: dark,
            ratio: pixelRatio,
          );
      if (frame.activeTransform != null) {
        if (pixelRatio != null && (vello?.leftToTexture ?? false)) {
          _above.add(active);
        } else {
          active(canvas);
        }
      }
      if (frame.selection case final selection?) {
        final floating = !(pixelRatio != null && selection.pivot.isNotEmpty && (vello?.paintFloating() ?? false));
        void paint(ui.Canvas canvas) =>
            _paintSelection(canvas, selection, selectionChrome, pixelRatio: pixelRatio, floating: floating, darkPaper: dark);
        if (pixelRatio != null && (vello?.leftToTexture ?? false)) {
          _above.add(paint);
        } else {
          paint(canvas);
        }
      }
      _clearReleaseHandoff();
      _recordInkPath(hasInk: frame.tiles.isNotEmpty || frame.activeTransform != null || _hasFloatingInk(frame));
      return;
    }

    final still = frame.pages.every((page) => page.activeTransform == null) &&
        (frame.selection?.pivot.isEmpty ?? true);
    final gpuFrames = composer?.gpuFrames;
    final composed = pixelRatio != null && still &&
        _composed(canvas, pixelRatio, (canvas) => _paintPages(canvas, frame, pixelRatio));
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    if (!composed) {
      _paintPages(canvas, frame, pixelRatio);
    }
    _clearReleaseHandoff();
    if (frame.selection case final selection?) {
      _paintSelection(canvas, selection, selectionChrome, darkPaper: _isFloatingDarkPaper(frame));
    }
    _recordInkPath(
      hasInk: frame.pages.any((p) => p.tiles.isNotEmpty || p.activeTransform != null) || _hasFloatingInk(frame),
      composedPath: composed
          ? (gpuFrames != composer?.gpuFrames ? VelloPresentationPath.gpuReadback : VelloPresentationPath.cpuReadback)
          : null,
    );
  }

  static bool _hasFloatingInk(FrameOut frame) =>
      (frame.selection?.pivot.isNotEmpty ?? false) && (frame.selection?.hasInk ?? false);

  void _recordInkPath({required bool hasInk, VelloPresentationPath? composedPath}) {
    if (!hasInk) {
      _lastInkPath = InkPresentationPath.unknown;
      return;
    }
    final path = composedPath ?? vello?.activePath;
    if (path == null) {
      _lastInkPath = _usedCachedStill
          ? InkPresentationPath.cachedFallback
          : (_drewVectorInk ? InkPresentationPath.vectorFallback : InkPresentationPath.unknown);
      return;
    }
    if (_usedCachedStill) {
      _lastInkPath = path == VelloPresentationPath.vectorFallback
          ? InkPresentationPath.cachedFallback
          : InkPresentationPath.mixed;
      return;
    }
    if (_drewVectorInk && path != VelloPresentationPath.vectorFallback) {
      _lastInkPath = InkPresentationPath.mixed;
      return;
    }
    _lastInkPath = switch (path) {
      VelloPresentationPath.gpuDirect => InkPresentationPath.gpuDirect,
      VelloPresentationPath.gpuReadback => InkPresentationPath.gpuReadback,
      VelloPresentationPath.cpuReadback => InkPresentationPath.cpuReadback,
      VelloPresentationPath.mixed => InkPresentationPath.mixed,
      VelloPresentationPath.vectorFallback => InkPresentationPath.vectorFallback,
    };
  }

  void _paintPages(ui.Canvas canvas, FrameOut frame, double? pixelRatio) {
    final viewportRect =
        viewport.width > 0 && viewport.height > 0 ? ui.Offset.zero & viewport : null;
    final interim = vello?.moving ?? false;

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
      _paintTiles(canvas, page.tiles, ratio: pixelRatio, interim: interim);
      _paintActive(
        canvas,
        page.activeMesh,
        page.activeStyle,
        page.activeTransform,
        darkPaper: dark,
        ratio: pixelRatio,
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
      _paintTiles(canvas, page.tiles, ratio: pixelRatio, interim: interim);
      _paintActive(
        canvas,
        page.activeMesh,
        page.activeStyle,
        page.activeTransform,
        darkPaper: dark,
        ratio: pixelRatio,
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
  }

  bool _composed(ui.Canvas canvas, double pixelRatio, void Function(ui.Canvas) paint) {
    final composer = this.composer;
    if (composer == null || viewport.isEmpty || !_fitsImage(viewport, pixelRatio)) return false;
    final recording = VelloCanvas(viewport, pixelRatio, composer.idOf);
    paint(recording);
    final scene = recording.finish();
    if (scene == null) {
      composer.refused(recording.refused ?? 'unbalanced saves');
      return false;
    }
    return composer.show(canvas, scene, pixelRatio);
  }

  bool _velloCovers(List<core.VisibleTile> tiles, double ratio) {
    final vello = this.vello;
    if (vello == null) return false;
    var any = false;
    for (final tile in tiles) {
      if (!_pictures.containsKey(tile.id)) continue;
      if (!vello.canPaint(tile, ratio, interim: vello.moving)) return false;
      any = true;
    }
    return any;
  }

  _Placed _placement(core.VisibleTile tile) =>
      (tile.id, tile.transform, _stamps[tile.id] ?? 0, _penBounds[tile.id], tile.contentGeneration);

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
      final (id, from, stamp, ink, _) = source(i);
      if (ink == null) return false;
      final a = origin(from) + ink.bounds.topLeft * from.scale;
      final b = origin(from) + ink.bounds.bottomRight * from.scale;
      captured = captured && safe.contains(a) && safe.contains(b);
      final projected = ui.Rect.fromPoints(offset + a * scale, offset + b * scale);
      if (visible == next.tiles.length || next.tiles[visible].$1 != id) {
        if (projected.overlaps(screen.inflate((scale + 1) / ratio))) return false;
        continue;
      }
      final (_, to, version, _, _) = next.tiles[visible++];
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
    _usedCachedStill = true;
    canvas.save();
    canvas.clipRect(screen, doAntiAlias: false);
    canvas.translate(offset.dx, offset.dy);
    canvas.scale(scale / ratio);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
    canvas.drawImage(_still!, ui.Offset.zero, paint);
    if (_top case final image?) {
      canvas.drawImage(image, _topOffset * ratio, paint);
    }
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
      final (id, from, stamp, _, _) = i < kept.tiles.length ? kept.tiles[i] : top![i - kept.tiles.length];
      final (target, to, version, _, _) = next.tiles[i];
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
        final topOffset = _topOffset;
        void shifted(ui.Canvas target) {
          target.save();
          target.clipRect(ui.Offset.zero & viewport, doAntiAlias: false);
          target.translate(shift.dx / pixelRatio, shift.dy / pixelRatio);
          _drawImage(target, base, pixelRatio);
          if (top != null) _drawImage(target, top, pixelRatio, offset: topOffset);
          target.restore();
        }
        final count = kept.tiles.length + (_topKey?.length ?? 0);
        if (count == tiles.length) {
          _lastKey = key;
          _usedCachedStill = true;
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
          final topOffset = _topOffset;
          _still = _rasterize(viewport, pixelRatio, (canvas) {
            _drawImage(canvas, base, pixelRatio);
            _drawImage(canvas, top, pixelRatio, offset: topOffset);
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
            final handoff = _takeReleaseHandoff(rest, key.view);
            if (handoff != null) {
              _top = handoff.$1;
              _topOffset = handoff.$2;
              _topKey = rest;
            } else {
              _top = _rasterize(viewport, pixelRatio, (canvas) => _paintTiles(canvas, above));
              _topOffset = ui.Offset.zero;
              _topKey = rest;
            }
          }
        }
        _clearReleaseHandoff();
        _usedCachedStill = true;
        _drawImage(canvas, _still!, pixelRatio);
        if (_top case final top?) {
          _drawImage(canvas, top, pixelRatio, offset: _topOffset);
        } else {
          _paintTiles(canvas, above);
        }
        return;
      }
    }
    _dropTop();
    if (!key.same(_stillKey)) {
      final oldKey = _stillKey;
      final viewReset = oldKey != null &&
          (oldKey.view.size != key.view.size ||
              oldKey.view.ratio != key.view.ratio ||
              oldKey.view.overlap != key.view.overlap ||
              oldKey.view.paper != key.view.paper);
      if (viewReset) {
        relieve();
        _still?.dispose();
        _still = null;
        _stillKey = null;
      } else {
        final cached = fits ? _takeCachedStill(key) : null;
        if (_still != null && oldKey != null) {
          _stashStill(_still!, oldKey);
        } else {
          _still?.dispose();
        }
        _still = cached;
        _stillKey = cached == null ? null : key;
        if (cached != null) {
          _lastKey = key;
          _usedCachedStill = true;
          _drawImage(canvas, cached, pixelRatio);
          return;
        }
      }
    }
    final settled = key.same(_lastKey) || key.keptTilesStillSince(_lastKey);
    _lastKey = key;
    if (_still == null && settled && fits) {
      _still = _rasterize(viewport, pixelRatio, draw);
      _stillKey = key;
    }
    final image = _still;
    if (image == null) return draw(canvas);
    _usedCachedStill = true;
    _drawImage(canvas, image, pixelRatio);
  }

  void _stashStill(ui.Image image, _StillKey key) {
    final bytes = image.width * image.height * 4;
    if (key.tiles.isEmpty || !key.tiles.every((t) => t.$5 != null) || bytes > _maxStillCacheBytes) {
      image.dispose();
      return;
    }
    for (var i = _stillCache.length - 1; i >= 0; i--) {
      if (_stillCache[i].key.same(key)) {
        final old = _stillCache.removeAt(i);
        _stillCacheBytes -= old.bytes;
        old.image.dispose();
      }
    }
    _stillCache.add((image: image, key: key, bytes: bytes));
    _stillCacheBytes += bytes;
    while (_stillCache.length > _maxStillCacheEntries || _stillCacheBytes > _maxStillCacheBytes) {
      final evicted = _stillCache.removeAt(0);
      _stillCacheBytes -= evicted.bytes;
      evicted.image.dispose();
    }
  }

  ui.Image? _takeCachedStill(_StillKey key) {
    for (var i = _stillCache.length - 1; i >= 0; i--) {
      if (_stillCache[i].key.same(key)) {
        final hit = _stillCache.removeAt(i);
        _stillCacheBytes -= hit.bytes;
        _stillCacheHits++;
        return hit.image;
      }
    }
    return null;
  }

  void relieve() {
    for (final entry in _stillCache) {
      entry.image.dispose();
    }
    _stillCache.clear();
    _stillCacheBytes = 0;
  }

  void _drawImage(ui.Canvas canvas, ui.Image image, double pixelRatio, {ui.Offset offset = ui.Offset.zero}) {
    canvas.save();
    if (offset != ui.Offset.zero) canvas.translate(offset.dx, offset.dy);
    canvas.scale(1 / pixelRatio);
    canvas.drawImage(image, ui.Offset.zero, ui.Paint());
    canvas.restore();
  }

  void _dropTop() {
    _top?.dispose();
    _top = null;
    _topOffset = ui.Offset.zero;
    _topKey = null;
  }

  void _clearReleaseHandoff() {
    _releaseHandoff?.image.dispose();
    _releaseHandoff = null;
  }

  (ui.Image, ui.Offset)? _takeReleaseHandoff(
    List<_Placed> rest,
    ({
      ui.Size size,
      double ratio,
      HighlighterOverlap overlap,
      PaperSpecOut paper,
      core.InfinitePatternFrame? pattern,
      bool inkOnly,
    }) view,
  ) {
    final handoff = _releaseHandoff;
    if (handoff == null) return null;
    if (handoff.ratio != view.ratio ||
        handoff.size != view.size ||
        handoff.overlap != view.overlap ||
        handoff.darkPaper != isDarkPaper(view.paper.paperColor) ||
        handoff.placed.length != rest.length) {
      _clearReleaseHandoff();
      return null;
    }
    ui.Offset? shift;
    final safe = (ui.Offset.zero & view.size).deflate(1 / view.ratio);
    for (var i = 0; i < rest.length; i++) {
      final (fromId, fromTf, fromStamp, fromInk, _) = handoff.placed[i];
      final (toId, toTf, toStamp, toInk, _) = rest[i];
      final bounds = fromInk?.bounds ?? toInk?.bounds;
      if (fromId != toId || fromStamp != toStamp || fromTf.scale != toTf.scale || bounds == null) {
        _clearReleaseHandoff();
        return null;
      }
      final delta = ui.Offset(toTf.translateX - fromTf.translateX, toTf.translateY - fromTf.translateY) * view.ratio;
      if (!delta.isFinite) {
        _clearReleaseHandoff();
        return null;
      }
      shift ??= ui.Offset(delta.dx.roundToDouble(), delta.dy.roundToDouble());
      if ((delta - shift).distanceSquared > 1e-4) {
        _clearReleaseHandoff();
        return null;
      }
      final fromOrigin = ui.Offset(fromTf.translateX, fromTf.translateY);
      if (!safe.contains(fromOrigin + bounds.topLeft * fromTf.scale) ||
          !safe.contains(fromOrigin + bounds.bottomRight * fromTf.scale)) {
        _clearReleaseHandoff();
        return null;
      }
    }
    _releaseHandoff = null;
    return (handoff.image, ui.Offset(shift!.dx / view.ratio, shift.dy / view.ratio));
  }

  void _lift(List<core.VisibleTile> tiles, Float32List pivot, {required bool darkPaper}) {
    _dropFloating();
    _pieces = [
      for (final tile in tiles)
        core.VisibleTile(id: tile.id, bounds: tile.bounds, transform: core.Transform(scale: tile.transform.scale,
            translateX: tile.transform.translateX - pivot[0], translateY: tile.transform.translateY - pivot[1])),
    ];
    final placed = [for (final tile in tiles) _placement(tile)];
    _liftedPlaced = (
      placed: placed,
      px: pivot[0],
      py: pivot[1],
      overlap: _overlap,
      darkPaper: darkPaper,
    );
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..translate(-pivot[0], -pivot[1]);
    for (final tile in tiles) {
      final picture = _pictures.remove(tile.id);
      final stamp = _stamps.remove(tile.id);
      final penBounds = _penBounds.remove(tile.id);
      final penOnly = _penOnly.remove(tile.id);
      final retained = _retained.remove(tile.id);
      if (retained != null) _retainedDirty = true;
      if (picture == null) continue;
      _lifted[tile.id] = (
        picture: picture,
        stamp: stamp,
        penOnly: penOnly,
        penBounds: penBounds,
        retained: retained,
      );
      _withTransform(canvas, tile.transform, () => canvas.drawPicture(picture.picture));
    }
    _floating = recorder.endRecording();
    final top = _top;
    final topOffset = _topOffset;
    final view = _lastKey?.view;
    if (top != null &&
        topOffset == ui.Offset.zero &&
        view != null &&
        view.overlap == _overlap &&
        isDarkPaper(view.paper.paperColor) == darkPaper &&
        listEquals(placed, _topKey) &&
        _lifted.length == tiles.length) {
      _handoff = (
        image: top,
        ratio: view.ratio,
        size: view.size,
        overlap: view.overlap,
        darkPaper: darkPaper,
      );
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
  int get debugImageBytes =>
      _stillCacheBytes +
      [_still, _top, _floatingImage, _handoff?.image, _releaseHandoff?.image].fold(0, (sum, image) =>
          sum + (image == null ? 0 : image.width * image.height * 4));

  void _dropFloating() {
    _pieces = null;
    _liftedPlaced = null;
    _floating?.dispose();
    _floating = null;
    for (final saved in _lifted.values) {
      saved.picture.release();
    }
    if (_lifted.isNotEmpty) _retainedDirty = true;
    _lifted.clear();
    _handoff?.image.dispose();
    _handoff = null;
    _floatingImage?.dispose();
    _floatingImage = null;
    _floatingKey = null;
  }

  bool _paintMovedImage(
    ui.Canvas canvas,
    SelectionOut selection,
    double pixelRatio,
    double px,
    double py, {
    required bool darkPaper,
  }) {
    final picture = _floating;
    final b = selection.bounds;
    if (picture == null || selection.scale != 1 || selection.angle != 0 || b.length != 4) return false;
    final box = ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]).inflate(2);
    if (!(ui.Offset.zero & viewport).contains(box.topLeft) ||
        !(ui.Offset.zero & viewport).contains(box.bottomRight)) {
      return false;
    }
    if (!_fitsImage(viewport, pixelRatio)) return false;
    final key = (
      ratio: pixelRatio,
      size: viewport,
      px: px,
      py: py,
      overlap: _overlap,
      darkPaper: darkPaper,
    );
    if (key != _floatingKey) {
      _floatingImage?.dispose();
      final handoff = _handoff;
      _handoff = null;
      if (handoff != null &&
          handoff.ratio == pixelRatio &&
          handoff.size == viewport &&
          handoff.overlap == _overlap &&
          handoff.darkPaper == darkPaper) {
        _floatingImage = handoff.image;
      } else {
        handoff?.image.dispose();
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

  void _paintSelection(ui.Canvas canvas, SelectionOut selection, bool chrome, {double? pixelRatio,
      bool floating = true, bool darkPaper = false}) {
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
      final movedImage = floating && pixelRatio != null &&
          _paintMovedImage(canvas, selection, pixelRatio, px, py, darkPaper: darkPaper);
      if (movedImage) _usedCachedStill = true;
      canvas.translate(px + moved[0], py + moved[1]);
      canvas.rotate(selection.angle);
      canvas.scale(selection.scale);
      if (_floating case final picture? when floating && !movedImage) {
        _drewVectorInk = true;
        canvas.drawPicture(picture);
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
    vello?.onRetainedLost = null;
    vello?.dispose();
    composer?.dispose();
    if (_ownsEmbeds) embeds.dispose();
    _dropFloating();
    _clearReleaseHandoff();
    relieve();
    _still?.dispose();
    _still = null;
    _stillKey = null;
    _lastKey = null;
    _dropTop();
    for (final picture in _pictures.values) {
      picture.release();
    }
    _pictures.clear();
    _stamps.clear();
    _retained.clear();
    _lastAcked.clear();
    onRetainedAcks?.call(const []);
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
    final alpha = darkPaperHighlighterAlpha(overlap);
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

class RecordingPainter extends CustomPainter {
  RecordingPainter(this.picture);

  final ui.Picture picture;

  @override
  void paint(ui.Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    canvas.drawPicture(picture);
  }

  @override
  bool shouldRepaint(RecordingPainter oldDelegate) => oldDelegate.picture != picture;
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

class _SharedPicture {
  _SharedPicture(this.picture);

  final ui.Picture picture;
  int _refs = 1;

  _SharedPicture retain() {
    _refs++;
    return this;
  }

  void release() {
    if (--_refs == 0) {
      picture.dispose();
    }
  }
}

typedef _PenInk = ({ui.Rect bounds, int contours});
typedef _Placed = (BigInt, core.Transform, int, _PenInk?, BigInt?);

bool _samePlaced(_Placed a, _Placed b) {
  if (a.$1 != b.$1 || a.$2 != b.$2) return false;
  final ga = a.$5, gb = b.$5;
  if (ga != null && gb != null) return ga == gb;
  return a.$3 == b.$3;
}

class _StillKey {
  _StillKey(this.view, this.tiles);

  final ({ui.Size size, double ratio, HighlighterOverlap overlap, PaperSpecOut paper,
    core.InfinitePatternFrame? pattern, bool inkOnly}) view;
  final List<_Placed> tiles;

  bool same(_StillKey? other) {
    if (other == null || view != other.view || tiles.length != other.tiles.length) return false;
    for (var i = 0; i < tiles.length; i++) {
      if (!_samePlaced(tiles[i], other.tiles[i])) return false;
    }
    return true;
  }

  bool startsWith(_StillKey other) {
    if (view != other.view || tiles.length < other.tiles.length) return false;
    for (var i = 0; i < other.tiles.length; i++) {
      if (!_samePlaced(tiles[i], other.tiles[i])) return false;
    }
    return true;
  }

  bool keptTilesStillSince(_StillKey? other) {
    if (other == null || view != other.view) return false;
    final before = {for (final (id, transform, stamp, _, gen) in other.tiles) (id, gen ?? BigInt.from(stamp)): transform};
    var shared = false;
    for (final (id, transform, stamp, _, gen) in tiles) {
      final old = before[(id, gen ?? BigInt.from(stamp))];
      if (old == null) continue;
      if (old != transform) return false;
      shared = true;
    }
    return shared;
  }
}
