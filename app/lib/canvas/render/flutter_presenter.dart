import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'embed_images.dart';
import 'frame_presenter.dart';
import 'paper_painter.dart';
import 'vello_compose.dart';
import 'vello_screen_ink.dart';
import 'vello_screen_upload.dart';
import 'vello_tiles.dart';
import 'pinned_card.dart';
import 'text_boxes.dart';
import '../../settings.dart';
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../src/rust/stroke.dart';
import '../../theme/brand.dart';

export 'highlighter.dart' show highlighterInk, highlighterStrength;
export 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;

typedef Glow = (core.Transform, List<(ui.Path, ui.Paint)>);
typedef _ShownGlow = ({List<Glow> under, List<Glow> floating, InkPose pose, (double, double) stretch});

class TilePictures implements FramePresenter, ScreenFramePresenter, ScreenStyle, LayeredPresenter, InkPathReporter {
  TilePictures({
    EmbedImages? embeds,
    this.vello,
    this.composer,
    this.onRetainedAcks,
    ScreenUpload? screenUpload,
    this.screenRasterOnMiss = true,
  }) : _ownsEmbeds = embeds == null,
       embeds = embeds ?? EmbedImages((id) => imageAssetBytes(assetId: id)),
       screenUpload = screenUpload ?? ScreenUpload(const BridgeCompositor(preferGpu: false), () {}) {
    this.embeds.addListener(invalidateScreen);
    if (onRetainedAcks != null) {
      vello?.onRetainedLost = _onVelloRetainedLost;
    }
  }

  final VelloTiles? vello;
  final VelloComposer? composer;
  final ScreenUpload screenUpload;
  final bool screenRasterOnMiss;
  final void Function(List<RetainedTileAck>)? onRetainedAcks;
  final EmbedImages embeds;
  final bool _ownsEmbeds;
  final texts = TextBoxes();
  final _textImages = <String, ui.Image>{};
  @override
  double pixelRatio = 1;
  bool _disposed = false;

  final Map<BigInt, _RetainedInk> _pictures = {};
  final _above = <void Function(ui.Canvas)>[];
  ui.Picture? _screenAbove;
  ui.PictureRecorder? _overRecorder;
  ui.Picture? _over;

  Set<int> _livePages = const {};

  Set<int> get livePages => _livePages;

  @override
  set livePages(Set<int> ids) {
    if (setEquals(ids, _livePages)) return;
    _livePages = ids;
    invalidateScreen();
  }

  @override
  bool get leftOver => (_over ?? screenUpload.held?.over) != null;

  @override
  void paintOver(ui.Canvas canvas) => canvas.drawPicture((_over ?? screenUpload.held!.over)!);

  @override
  void paintOnPage(ui.Canvas canvas, List<EmbedFrame> pinned, int page) {
    final at = pinned.indexWhere((embed) => embed.id == page);
    final card = pinned[at].card(viewport);
    canvas.clipRRect(card);
    _paintEmbeds(canvas, [
      for (final embed in pinned.skip(at + 1))
        if (embed.card(viewport).outerRect.overlaps(card.outerRect)) embed,
    ]);
  }

  ui.Canvas _overPages(ui.Canvas canvas) =>
      livePages.isEmpty ? canvas : ui.Canvas(_overRecorder = ui.PictureRecorder());

  ui.Picture? _takeOver() {
    final over = _overRecorder?.endRecording();
    _overRecorder = null;
    return over;
  }
  _ShownGlow? _shownGlow;
  _ShownGlow? _lastGlow;

  @override
  bool get leftAbove => _screenAbove != null || _above.isNotEmpty;

  @override
  void paintAbove(ui.Canvas canvas) {
    if (_screenAbove case final picture?) {
      canvas.drawPicture(picture);
      return;
    }
    for (final paint in _above) {
      paint(canvas);
    }
    if (_lastInkPath != InkPresentationPath.unknown) _recordInkPath(hasInk: true);
  }

  final Map<BigInt, ({BigInt generation, bool darkPaper, HighlighterOverlap overlap})> _retained = {};
  final Map<BigInt, BigInt> _lastAcked = {};
  bool _retainedDirty = false;
  int _picturesRecorded = 0;
  int _liftedReused = 0;
  int _clonedReused = 0;
  int _lastChangedMeshTiles = 0;
  bool _lastSelectionDropped = false;
  _RetainedInk? _floatingMesh;
  ({String outline, double ratio, ui.Size viewport, ui.Rect rect, ui.Image image})? _outlineImage;
  final _damagedImages = <(double, double, double, bool), ui.Image>{};
  final Map<
    BigInt,
    ({_RetainedInk picture, ({BigInt generation, bool darkPaper, HighlighterOverlap overlap})? retained})
  >
  _lifted = {};

  @visibleForTesting
  int get debugPicturesRecorded => _picturesRecorded;

  @visibleForTesting
  int get debugLiftedReused => _liftedReused;

  @visibleForTesting
  int get debugClonedReused => _clonedReused;

  @visibleForTesting
  int get debugLastChangedMeshTiles => _lastChangedMeshTiles;

  @visibleForTesting
  bool get debugLastSelectionDropped => _lastSelectionDropped;

  @visibleForTesting
  int get debugRetainedCount => _retained.length;

  @visibleForTesting
  int get debugPicturesCount => _pictures.length;

  List<core.VisibleTile>? _pieces;

  bool roundEmbeds = true;

  TilePictures createExportPresenter({EmbedImages? decoded}) {
    final copy = TilePictures(embeds: decoded)
      ..viewport = viewport
      ..overlap = overlap
      ..pixelRatio = pixelRatio
      ..deskColor = deskColor
      ..pageWidthMm = pageWidthMm
      ..pageHeightMm = pageHeightMm
      ..assets = assets;
    copy._pictures.addAll(_pictures);
    copy._retained.addAll(_retained);
    copy._floatingMesh = _floatingMesh;
    copy._pieces = _pieces?.toList();
    copy._lifted.addAll(_lifted);
    return copy;
  }

  InkPresentationPath _lastInkPath = InkPresentationPath.unknown;
  CompositionPresentationPath _lastCompositionPath = CompositionPresentationPath.unknown;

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

  ui.Size get viewport => _viewport;
  @override
  set viewport(ui.Size size) {
    _viewport = size;
    vello?.viewport = size;
  }

  ui.Size _viewport = ui.Size.zero;

  @override
  ui.Color deskColor = BrandTokens.light.desk;

  @override
  double pageWidthMm = 210.0;
  @override
  double pageHeightMm = 297.0;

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
        final sourceId = tile.clonedFrom;
        final generation = tile.contentGeneration;
        if (sourceId != null &&
            generation != null &&
            onRetainedAcks != null &&
            _retained[tile.id]?.generation != generation) {
          final source = _pictures[sourceId] ?? _lifted[sourceId]?.picture;
          final sourceMeta = _retained[sourceId] ?? _lifted[sourceId]?.retained;
          if (source != null &&
              sourceMeta != null &&
              sourceMeta.overlap == overlap &&
              sourceMeta.darkPaper == darkPaper) {
            _pictures[tile.id] = source;
            _retained[tile.id] = (generation: generation, darkPaper: darkPaper, overlap: overlap);
            _retainedDirty = true;
            _clonedReused++;
          }
        }
        if (generation != null && _retained[tile.id]?.generation != generation) {
          _pictures.remove(tile.id);
          if (_retained.remove(tile.id) != null) _retainedDirty = true;
        }
        continue;
      }
      _pictures[tile.id] = _RetainedInk(mesh, tile.changedStyles);
      _picturesRecorded++;
      if (tile.contentGeneration case final generation?) {
        _retained[tile.id] = (generation: generation, darkPaper: darkPaper, overlap: overlap);
      } else {
        _retained.remove(tile.id);
      }
      _retainedDirty = true;
    }
  }

  void _restoreRetainedLifted(FrameOut frame) {
    if (onRetainedAcks == null || _lifted.isEmpty) return;
    void restoreFrom(List<core.VisibleTile> tiles, bool darkPaper) {
      for (final tile in tiles) {
        final generation = tile.contentGeneration;
        if (tile.changedMesh != null || generation == null) continue;
        final saved = _lifted[tile.id];
        final meta = saved?.retained;
        if (saved == null ||
            meta?.generation != generation ||
            meta?.darkPaper != darkPaper ||
            meta?.overlap != overlap) {
          continue;
        }
        _lifted.remove(tile.id);
        _pictures[tile.id] = saved.picture;
        _retained[tile.id] = meta!;
        _retainedDirty = true;
        _liftedReused++;
      }
    }

    if (frame.spaceKind == SpaceKind.infinite) {
      restoreFrom(frame.tiles, _isFloatingDarkPaper(frame));
    } else {
      for (final page in frame.pages) {
        restoreFrom(page.tiles, isDarkPaper(page.paper.paperColor));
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
      if (meta.overlap == _overlap && _pictures[entry.key]?.inkFor(_overlap, meta.darkPaper) != null) {
        current[entry.key] = meta.generation;
      } else if (meta.overlap == _overlap &&
          v?.hasRetainedGeneration(entry.key, meta.generation, overlap: _overlap, darkPaper: meta.darkPaper) == true) {
        current[entry.key] = meta.generation;
      }
    }
    for (final entry in _lifted.entries) {
      final meta = entry.value.retained;
      if (meta != null && meta.overlap == _overlap && entry.value.picture.inkFor(_overlap, meta.darkPaper) != null) {
        current[entry.key] = meta.generation;
      } else if (meta != null &&
          meta.overlap == _overlap &&
          (v == null ||
              v.hasRetainedGeneration(entry.key, meta.generation, overlap: _overlap, darkPaper: meta.darkPaper))) {
        current[entry.key] = meta.generation;
      }
    }
    if (current.length == _lastAcked.length && current.entries.every((e) => _lastAcked[e.key] == e.value)) {
      return;
    }
    _lastAcked
      ..clear()
      ..addAll(current);
    cb([for (final entry in current.entries) RetainedTileAck(id: entry.key, generation: entry.value)]);
  }

  void _paintTiles(VelloCanvas canvas, List<core.VisibleTile> tiles, {required bool darkPaper}) {
    for (final tile in tiles) {
      final content = _pictures[tile.id];
      if (content == null) {
        if (tile.contentGeneration != null) canvas.refused ??= 'missing retained ink';
        continue;
      }
      final ink = content.inkFor(overlap, darkPaper);
      if (ink == null) {
        canvas.refused ??= 'ink Vello cannot draw';
        return;
      }
      _withTransform(canvas, tile.transform, () => canvas.drawInk(ink));
    }
  }

  void _paintActive(
    VelloCanvas canvas,
    Mesh mesh,
    core.StyleRun? style,
    core.Transform? transform, {
    required bool darkPaper,
  }) {
    if (transform == null || (mesh.indices.isEmpty && mesh.outlineCounts.isEmpty)) return;
    final ink = VelloInk.of(mesh, style == null ? null : [style], overlap: overlap, darkPaper: darkPaper, frame: true);
    if (ink == null) {
      canvas.refused ??= 'live ink';
      return;
    }
    _withTransform(canvas, transform, () => canvas.drawInk(ink));
  }

  static final _noBounds = Float32List(4);
  static const _identity = core.Transform(scale: 1, translateX: 0, translateY: 0);

  void _updateVello(VelloTiles vello, FrameOut frame) {
    final tiles = <core.VisibleTile>[];
    final dark = <BigInt>{};
    void live(Mesh mesh, core.StyleRun? style, core.Transform? transform, bool darkPaper) {
      if (transform == null || (mesh.indices.isEmpty && mesh.outlineCounts.isEmpty)) return;
      tiles.add(
        core.VisibleTile(
          id: VelloTiles.liveId,
          transform: transform,
          changedMesh: mesh,
          changedStyles: style == null ? null : [style],
          bounds: _noBounds,
        ),
      );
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
    if (_isFloatingDarkPaper(frame)) dark.addAll([for (final piece in _pieces ?? const <core.VisibleTile>[]) piece.id]);
    vello.update(
      [
        for (final tile in tiles)
          if (tile.changedMesh != null || tile.contentGeneration != null)
            tile
          else if (_pictures[tile.id] case final picture?
              when !vello.hasRetainedInk(tile.id, overlap: overlap, darkPaper: dark.contains(tile.id)))
            core.VisibleTile(
              id: tile.id,
              transform: tile.transform,
              changedMesh: picture.mesh,
              changedStyles: picture.styles,
              bounds: tile.bounds,
              contentGeneration: tile.contentGeneration,
              clonedFrom: tile.clonedFrom,
            )
          else if (_pictures.containsKey(tile.id))
            tile,
      ],
      pixelRatio,
      style: VelloStyle(overlap: overlap, darkPaper: dark),
    );
  }

  @override
  void update(FrameOut frame) {
    _alive();
    _lastGlow = _shownGlow;
    _shownGlow = null;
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
      _restoreRetainedLifted(frame);
      _dropFloating();
    } else if (selection.mesh case final mesh?) {
      _dropFloating();
      final content = _RetainedInk(mesh, selection.styles);
      _floatingMesh = content;
      _pieces = [
        for (final (i, (piece, styles)) in VelloInk.split(mesh, selection.styles).indexed)
          core.VisibleTile(
            id: VelloTiles.floatingId - BigInt.from(i),
            transform: _identity,
            changedMesh: piece,
            changedStyles: styles,
            bounds: _noBounds,
          ),
      ];
    } else if (selection.lifted case final lifted?) {
      _lift(lifted, selection.pivot, darkPaper: _isFloatingDarkPaper(frame));
    }
    composer?.writing = frame.activeTransform != null || frame.pages.any((page) => page.activeTransform != null);
    if (vello case final vello?) {
      final pieces = _pieces;
      if (selection != null && selection.hasInk && selection.bounds.length == 4) vello.prepareFloating();
      vello.floating = pieces == null || selection == null || selection.pivot.length != 2 || selection.moved.length != 2
          ? null
          : _floatingOf(selection, pieces);
      final rested = frame.rested;
      vello.showView(
        frame.viewRevision,
        rested: rested == null ? null : (rested.x, rested.y, rested.xx, rested.xy, rested.yx, rested.yy),
      );
      _updateVello(vello, frame);
      if (pieces != null && pieces.any((piece) => piece.changedMesh != null)) {
        _pieces = [
          for (final piece in pieces)
            core.VisibleTile(
              id: piece.id,
              transform: piece.transform,
              bounds: piece.bounds,
              contentGeneration: piece.contentGeneration,
            ),
        ];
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
          _pictures.remove(id);
          if (_retained.remove(id) != null) _retainedDirty = true;
        }
      }
    }
    _syncRetainedAcks();
  }

  @override
  void paint(ui.Canvas canvas, FrameOut frame, {bool selectionChrome = true, double? pixelRatio}) {
    final previousViewport = viewport;
    if (viewport.isEmpty) {
      final bounds = canvas.getLocalClipBounds();
      if (bounds.isFinite && !bounds.isEmpty) viewport = bounds.size;
    }
    final transform = canvas.getTransform();
    final outputRatio = pixelRatio ?? math.max(transform[0].abs(), transform[5].abs());
    try {
      _alive();
      _paintVelloScreen(
        canvas,
        frame,
        outputRatio.isFinite && outputRatio > 0 ? outputRatio : 1,
        pixelRatio != null,
        selectionChrome: selectionChrome,
      );
    } finally {
      viewport = previousViewport;
    }
  }

  @override
  void paintScreen(
    ui.Canvas canvas,
    FrameOut frame, {
    required double pixelRatio,
    required bool deviceAligned,
    bool selectionChrome = true,
  }) {
    _alive();
    _paintVelloScreen(canvas, frame, pixelRatio, deviceAligned, selectionChrome: selectionChrome);
  }

  void paintExportScreen(ui.Canvas canvas, FrameOut frame, {double pixelRatio = 2, bool selectionChrome = false}) {
    _alive();
    final outputPixels = (viewport.width * pixelRatio).ceil() * (viewport.height * pixelRatio).ceil();
    final maxPixels = math.max(1 << 21, outputPixels * 16);
    final painted = _paintSyncScreen(
      canvas,
      frame,
      pixelRatio,
      true,
      keepUpload: false,
      selectionChrome: selectionChrome,
      maxPixels: maxPixels,
      maxRuns: 1 << 22,
    );
    if (!painted) throw StateError('Could not paint the exact screen export');
  }

  @override
  FrameOut? screenFrame;

  @override
  void invalidateScreen() {
    screenUpload.invalidate();
    screenFrame = null;
    _outlineImage?.image.dispose();
    _outlineImage = null;
  }

  void _paintVelloScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio,
    bool deviceAligned, {
    bool selectionChrome = true,
  }) {
    _above.clear();
    _screenAbove?.dispose();
    _screenAbove = null;
    _over?.dispose();
    _over = null;
    final upload = screenUpload;
    final v = vello;
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final floating = _hasFloatingInk(frame);
    final live = frame.activeTransform;
    final activeTile =
        live != null && (frame.activeMesh.indices.isNotEmpty || frame.activeMesh.outlineCounts.isNotEmpty)
        ? core.VisibleTile(id: VelloTiles.liveId, transform: live, bounds: _noBounds)
        : null;
    final moving = v?.moving ?? false;
    bool ready(core.VisibleTile tile) =>
        _pictures.containsKey(tile.id) && v?.canPaint(tile, ratio, interim: moving) == true;
    final readyPages =
        !infinite &&
        (composer == null || livePages.isNotEmpty) &&
        !floating &&
        frame.pages.every((page) => page.activeTransform == null && page.tiles.every(ready));
    final readyInfinite =
        infinite &&
        (!floating || v?.canPaintFloating == true) &&
        (deviceAligned || v?.directEligible != true) &&
        frame.tiles.every(ready) &&
        (activeTile == null || v?.canPaint(activeTile, ratio) == true);
    if (readyInfinite || readyPages) {
      screenFrame = frame;
      if ((frame.tiles.isNotEmpty && v?.coversCommittedWithTexture == true) || floating) {
        upload.invalidate();
        _paintReadyScreen(canvas, frame, ratio, activeTile: activeTile, selectionChrome: selectionChrome);
        _over = _takeOver();
      } else {
        final recorder = ui.PictureRecorder();
        final readyCanvas = ui.Canvas(recorder);
        if (readyPages) {
          final ink = _overPages(readyCanvas);
          _paintPages(readyCanvas, frame, ratio, readyInk: true, over: ink);
          if (frame.selection case final selection? when selectionChrome && selection.outline.length >= 4) {
            _paintSelectionOutline(ink, selection.outline);
          }
          _lastCompositionPath = CompositionPresentationPath.flutterPaper;
          _recordInkPath(hasInk: frame.pages.any((page) => page.tiles.isNotEmpty));
        } else {
          _paintReadyScreen(readyCanvas, frame, ratio, activeTile: activeTile, selectionChrome: selectionChrome);
        }
        final picture = recorder.endRecording();
        upload.hold(frame, picture, over: _takeOver(), ink: lastInkPath, composition: lastCompositionPath);
        canvas.drawPicture(picture);
      }
      return;
    }
    if (viewport.isEmpty || !ratio.isFinite || ratio <= 0) return;
    if (screenRasterOnMiss &&
        (infinite || livePages.isNotEmpty) &&
        _paintSyncScreen(canvas, frame, ratio, deviceAligned, keepUpload: false, selectionChrome: selectionChrome)) {
      return;
    }
    if (livePages.isNotEmpty) {
      if (upload.held case final held?) {
        screenFrame = held.frame;
        upload.show(canvas);
        _lastInkPath = held.ink;
        _lastCompositionPath = held.composition;
        return;
      }
    }
    final boundedRatio = math.min(
      ratio,
      math.min(8191 / math.max(viewport.width, viewport.height), 4094 / math.sqrt(viewport.width * viewport.height)),
    );
    final sceneCanvas = VelloCanvas(viewport, boundedRatio, upload.ids.idOf, completeFrame: true);
    if (infinite) {
      final paper = frame.infinitePaper;
      if (paper != null) {
        paintInfinitePaper(sceneCanvas, viewport, paper, frame.infinitePattern);
      }
      _paintEmbeds(sceneCanvas, frame.pinnedEmbeds);
      _paintTiles(sceneCanvas, frame.tiles, darkPaper: paper != null && isDarkPaper(paper.paperColor));
      _paintActive(
        sceneCanvas,
        frame.activeMesh,
        frame.activeStyle,
        live,
        darkPaper: paper != null && isDarkPaper(paper.paperColor),
      );
    } else {
      _paintPages(sceneCanvas, frame, null);
    }
    final selection = frame.selection;
    if (selection != null) {
      _paintSceneOutline(sceneCanvas, selection.outline, boundedRatio);
      if (selection.pivot case [final px, final py] when selection.moved.length == 2) {
        sceneCanvas.save();
        sceneCanvas.translate(px + selection.moved[0], py + selection.moved[1]);
        sceneCanvas.rotate(selection.angle);
        sceneCanvas.scale(selection.scale);
        _drawFloating(sceneCanvas, darkPaper: _isFloatingDarkPaper(frame));
        sceneCanvas.restore();
      }
    }
    var exact = false;
    if (sceneCanvas.finish() case final scene?) {
      exact = upload.submit(
        ScreenUploadRequest(
          scene,
          frame,
          boundedRatio,
          (
            selection?.bounds.join(','),
            selection?.pivot.join(','),
            selection?.moved.join(','),
            selection?.angle,
            selection?.scale,
            selection?.stretch,
            selection?.hasEmbed,
            activeTile != null,
            floating,
            frame.spaceKind,
            frame.activePageIndex,
            frame.pageCount,
          ),
          [
            for (final embed in frame.floatingEmbeds)
              (embed.id, embed.picture, embed.name, embed.state, embed.damaged, embed.pageWidth, embed.rect.join(',')),
            for (final embed in frame.pinned) (embed.id, embed.picture, embed.textStamp, embed.selected),
          ],
        ),
      );
      if (exact) {
        upload.releaseHeld();
        composer?.recordScreenPresentation(gpu: upload.gpu);
      }
    } else {
      upload.retirePending();
      composer?.refused(sceneCanvas.refused ?? 'unbalanced frame');
    }
    while (_damagedImages.length > 8) {
      _damagedImages.remove(_damagedImages.keys.first)?.dispose();
    }
    while (_textImages.length > 4) {
      _textImages.remove(_textImages.keys.first)?.dispose();
    }
    if (!exact &&
        !infinite &&
        screenRasterOnMiss &&
        _paintSyncScreen(canvas, frame, ratio, deviceAligned, keepUpload: true, selectionChrome: selectionChrome)) {
      return;
    }
    screenFrame = upload.shownFrame;
    if (upload.show(canvas)) {
      if (upload.held case final held?) {
        _lastInkPath = held.ink;
        _lastCompositionPath = held.composition;
        return;
      }
      final shown = screenFrame!;
      _lastCompositionPath = CompositionPresentationPath.velloComposed;
      _recordInkPath(
        hasInk:
            shown.tiles.isNotEmpty ||
            shown.activeTransform != null ||
            _hasFloatingInk(shown) ||
            shown.pages.any((page) => page.tiles.isNotEmpty || page.activeTransform != null),
        composedPath: upload.gpu ? VelloPresentationPath.gpuReadback : VelloPresentationPath.cpuReadback,
      );
    } else {
      _lastInkPath = InkPresentationPath.unknown;
      if (screenRasterOnMiss &&
          infinite &&
          deviceAligned &&
          frame.tiles.isNotEmpty &&
          v?.coversCommittedWithTexture == true) {
        _paintReadyScreen(canvas, frame, ratio, activeTile: null, floatingInk: false);
      }
    }
  }

  bool _paintSyncScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio,
    bool deviceAligned, {
    required bool keepUpload,
    required bool selectionChrome,
    int? maxPixels,
    int? maxRuns,
  }) {
    final upload = screenUpload;
    final cache = vello;
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final floating = _hasFloatingInk(frame);
    final directFloating = floating && cache?.canPaintFloating == true;
    final direct =
        infinite &&
        frame.tiles.isNotEmpty &&
        deviceAligned &&
        cache?.coversCommittedWithTexture == true;
    final recorder = ui.PictureRecorder();
    final base = ui.Canvas(recorder);
    final under = _overPages(base);
    final inkRecorder = direct ? ui.PictureRecorder() : null;
    final output = inkRecorder == null ? under : ui.Canvas(inkRecorder);
    final ink = ScreenInk(viewport, ratio, maxPixels: maxPixels ?? 1 << 21, maxRuns: maxRuns ?? 1 << 20);
    var composed = false;
    var edges = false;

    void add(ui.Canvas canvas, VelloInk? content, core.Transform t) {
      if (content == null) throw const ScreenInkBudgetExceeded();
      ink.add(canvas, content, (a: t.scale, b: 0.0, c: 0.0, d: t.scale, x: t.translateX, y: t.translateY));
    }

    void tiles(ui.Canvas canvas, List<core.VisibleTile> items, bool dark) {
      for (final tile in items) {
        if (cache != null && !cache.coversCommittedWithTexture && cache.canPaint(tile, ratio, interim: cache.moving)) {
          ink.flush(canvas);
          _withTransform(canvas, tile.transform, () => cache.paint(canvas, tile, ratio, interim: cache.moving));
        } else {
          final content = _pictures[tile.id];
          if (content != null) {
            add(canvas, content.inkFor(overlap, dark), tile.transform);
          }
        }
      }
    }

    void active(ui.Canvas canvas, Mesh mesh, core.StyleRun? style, core.Transform? transform, bool dark) {
      if (transform == null || (mesh.indices.isEmpty && mesh.outlineCounts.isEmpty)) {
        return;
      }
      final tile = core.VisibleTile(id: VelloTiles.liveId, transform: transform, bounds: _noBounds);
      if (deviceAligned && cache != null && cache.canPaint(tile, ratio)) {
        ink.flush(canvas);
        _withTransform(canvas, transform, () => cache.paint(canvas, tile, ratio));
      } else {
        add(
          canvas,
          VelloInk.of(mesh, style == null ? null : [style], overlap: overlap, darkPaper: dark, frame: true),
          transform,
        );
      }
    }

    try {
      if (infinite) {
        final paper = frame.infinitePaper;
        final dark = paper != null && isDarkPaper(paper.paperColor);
        void background(ui.Canvas canvas) {
          if (paper != null) {
            paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
          }
          _paintEmbeds(canvas, frame.pinnedEmbeds);
        }

        composed = _composed(base, ratio, background);
        if (!composed) background(base);
        if (direct) edges = _paintUnderTexture(under, frame, ratio);
        if (!direct) tiles(under, frame.tiles, dark);
        active(output, frame.activeMesh, frame.activeStyle, frame.activeTransform, dark);
        ink.flush(output);
      } else {
        _paintPages(
          base,
          frame,
          ratio,
          over: under,
          onInk: (canvas, page, dark) {
            tiles(canvas, page.tiles, dark);
            active(canvas, page.activeMesh, page.activeStyle, page.activeTransform, dark);
            ink.flush(canvas);
          },
        );
      }
      if (frame.selection case final selection?) {
        if (selectionChrome && selection.outline.length >= 4) {
          _paintSelectionOutline(output, selection.outline);
        }
        if (floating && !(direct && directFloating)) {
          _paintSyncFloating(output, frame, selection, ink);
          ink.flush(output);
        }
      }
    } on ScreenInkBudgetExceeded {
      base.restoreToCount(1);
      recorder.endRecording().dispose();
      inkRecorder?.endRecording().dispose();
      _takeOver()?.dispose();
      if (cache != null && infinite && (!floating || cache.canPaintFloating)) {
        final live = frame.activeTransform;
        final activeTile = live != null &&
                (frame.activeMesh.indices.isNotEmpty || frame.activeMesh.outlineCounts.isNotEmpty)
            ? core.VisibleTile(id: VelloTiles.liveId, transform: live, bounds: _noBounds)
            : null;
        final activeRatio = math.min(
          ratio,
          math.sqrt((maxPixels ?? 1 << 21) * 0.75 / (viewport.width * viewport.height)),
        );
        final fallbackRecorder = ui.PictureRecorder();
        final fallbackCanvas = ui.Canvas(fallbackRecorder);
        final fallback = ScreenInk(
          viewport,
          activeRatio,
          maxPixels: maxPixels ?? 1 << 21,
          maxRuns: maxRuns ?? 1 << 20,
        );
        final paper = frame.infinitePaper;
        var fallbackReady = true;
        try {
          for (final tile in frame.tiles) {
            if (cache.canPaint(tile, ratio, interim: true)) continue;
            final content = _pictures[tile.id];
            final tileInk = content?.inkFor(overlap, paper != null && isDarkPaper(paper.paperColor));
            if (tileInk == null) {
              fallbackReady = false;
              break;
            }
            fallback.add(
              fallbackCanvas,
              tileInk,
              (a: tile.transform.scale, b: 0, c: 0, d: tile.transform.scale,
                x: tile.transform.translateX, y: tile.transform.translateY),
            );
          }
          if (fallbackReady && activeTile != null && !cache.canPaint(activeTile, ratio)) {
            final activeInk = VelloInk.of(
              frame.activeMesh,
              frame.activeStyle == null ? null : [frame.activeStyle!],
              overlap: overlap,
              darkPaper: paper != null && isDarkPaper(paper.paperColor),
              frame: true,
            );
            if (activeInk == null) {
              fallbackReady = false;
            } else {
              fallback.add(
                fallbackCanvas,
                activeInk,
                (a: live!.scale, b: 0, c: 0, d: live.scale, x: live.translateX, y: live.translateY),
              );
            }
          }
          if (fallbackReady) fallback.flush(fallbackCanvas);
        } on ScreenInkBudgetExceeded {
          fallbackReady = false;
        }
        if (!fallbackReady) {
          fallbackRecorder.endRecording().dispose();
          screenFrame = null;
          _recordInkPath(hasInk: false);
          return false;
        }
        final missingInk = fallbackRecorder.endRecording();
        _paintReadyScreen(
          canvas,
          frame,
          ratio,
          activeTile: activeTile != null && cache.canPaint(activeTile, ratio) ? activeTile : null,
          selectionChrome: selectionChrome,
          interimRaster: true,
          beforeTiles: (target) => target.drawPicture(missingInk),
        );
        _over = _takeOver();
        missingInk.dispose();
        screenFrame = frame;
        _recordInkPath(
          hasInk: frame.tiles.isNotEmpty || activeTile != null,
          composedPath: fallback.rendered ? VelloPresentationPath.cpuReadback : null,
        );
        return true;
      }
      return false;
    }
    if (direct && cache != null) {
      for (final tile in frame.tiles) {
        _withTransform(base, tile.transform, () => cache.paint(base, tile, ratio));
      }
      if (directFloating) cache.paintFloating();
      _screenAbove = inkRecorder!.endRecording();
    }
    final picture = recorder.endRecording();
    screenFrame = frame;
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    final hasInk =
        frame.tiles.isNotEmpty ||
        frame.activeTransform != null ||
        _hasFloatingInk(frame) ||
        frame.pages.any((page) => page.tiles.isNotEmpty || page.activeTransform != null);
    _recordInkPath(hasInk: hasInk);
    if (ink.rendered || edges) {
      _lastInkPath = switch (_lastInkPath) {
        InkPresentationPath.gpuDirect ||
        InkPresentationPath.gpuReadback ||
        InkPresentationPath.mixed => InkPresentationPath.mixed,
        _ => InkPresentationPath.cpuReadback,
      };
    }
    canvas.drawPicture(picture);
    if (direct) {
      upload.invalidate();
      picture.dispose();
      _over = _takeOver();
    } else {
      upload.hold(frame, picture, over: _takeOver(), ink: lastInkPath, composition: lastCompositionPath, retire: !keepUpload);
    }
    return true;
  }

  void _paintSyncFloating(ui.Canvas canvas, FrameOut frame, SelectionOut selection, ScreenInk ink) {
    if (selection.pivot.length != 2 || selection.moved.length != 2) {
      throw const ScreenInkBudgetExceeded();
    }
    final dark = _isFloatingDarkPaper(frame);
    final k = selection.scale;
    final a = math.cos(selection.angle) * k, b = math.sin(selection.angle) * k;
    final x = selection.pivot[0] + selection.moved[0], y = selection.pivot[1] + selection.moved[1];
    void add(_RetainedInk? content, core.Transform local) {
      if (content == null) return;
      final geometry = content.inkFor(overlap, dark);
      if (geometry == null) throw const ScreenInkBudgetExceeded();
      ink.add(canvas, geometry, (
        a: a * local.scale,
        b: b * local.scale,
        c: -b * local.scale,
        d: a * local.scale,
        x: x + a * local.translateX - b * local.translateY,
        y: y + b * local.translateX + a * local.translateY,
      ));
    }

    if (_floatingMesh case final mesh?) {
      add(mesh, _identity);
    } else if (_pieces case final pieces?) {
      for (final piece in pieces) {
        add(_lifted[piece.id]?.picture, piece.transform);
      }
    } else {
      throw const ScreenInkBudgetExceeded();
    }
  }

  void _paintReadyScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio, {
    required core.VisibleTile? activeTile,
    void Function(ui.Canvas)? beforeTiles,
    bool floatingInk = true,
    bool selectionChrome = true,
    bool interimRaster = false,
  }) {
    final paper = frame.infinitePaper;
    void background(ui.Canvas canvas) {
      if (paper != null && !viewport.isEmpty) {
        paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
      }
      _paintEmbeds(canvas, frame.pinnedEmbeds);
    }

    final composed = _composed(canvas, ratio, background);
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    if (!composed) background(canvas);
    final ink = _overPages(canvas);
    beforeTiles?.call(ink);
    final tiles = vello;
    final edges =
        (tiles?.coversCommittedWithTexture == true || tiles?.showsFloating == true) &&
        _paintUnderTexture(ink, frame, ratio);
    if (tiles != null) {
      for (final tile in frame.tiles) {
        _withTransform(
          ink,
          tile.transform,
          () => tiles.paint(ink, tile, ratio, interim: interimRaster || tiles.moving),
        );
      }
      if (activeTile != null) {
        void paint(ui.Canvas canvas) =>
            _withTransform(canvas, activeTile.transform, () => tiles.paint(canvas, activeTile, ratio));
        if (tiles.leftToTexture) {
          _above.add(paint);
        } else {
          paint(ink);
        }
      }
      if (floatingInk && _hasFloatingInk(frame)) tiles.paintFloating();
    }
    if (frame.selection?.outline case final outline? when selectionChrome && outline.length >= 4) {
      void paint(ui.Canvas canvas) => _paintSelectionOutline(canvas, outline);
      tiles?.leftToTexture == true ? _above.add(paint) : paint(ink);
    }
    _recordInkPath(
      hasInk: frame.tiles.isNotEmpty || activeTile != null || (floatingInk && _hasFloatingInk(frame)),
      composedPath: edges ? VelloPresentationPath.mixed : null,
    );
  }

  @override
  bool get leftBetween => _shownGlow?.floating.isNotEmpty ?? false;

  @override
  void paintBetween(ui.Canvas canvas) {
    final (:floating, pose: (x, y, xx, xy, yx, yy), stretch: (sx, sy), under: _) = _shownGlow!;
    canvas.transform(Matrix4(xx / sx, yx / sx, 0, 0, xy / sy, yy / sy, 0, 0, 0, 0, 1, 0, x, y, 0, 1).storage);
    paintGlow(canvas, floating);
  }

  List<Glow> _glowOf(Iterable<(core.Transform, _RetainedInk)> inks, bool dark) => [
    for (final (transform, picture) in inks)
      if (picture.highlightersFor(overlap, dark) case final paths when paths.isNotEmpty) (transform, paths),
  ];

  _ShownGlow _glowOn(VelloTiles texture, FrameOut frame) {
    final dark = _isFloatingDarkPaper(frame);
    final last = _lastGlow;
    final under = !texture.coversCommittedWithTexture
        ? const <Glow>[]
        : texture.holdsScreen && last != null
        ? last.under
        : _glowOf([
            for (final tile in frame.tiles)
              if (_pictures[tile.id] case final picture?) (tile.transform, picture),
          ], dark);
    if (last != null) {
      if (texture.draggedPose case final pose?) return (under: under, floating: last.floating, pose: pose, stretch: last.stretch);
    }
    final selection = frame.selection;
    if (!texture.showsFloating || selection == null || selection.pivot.length != 2 || selection.moved.length != 2) {
      return (under: under, floating: const [], pose: (0, 0, 1, 0, 0, 1), stretch: (1, 1));
    }
    return (
      under: under,
      floating: _glowOf([
        if (_floatingMesh case final mesh?)
          (_identity, mesh)
        else
          for (final piece in _pieces ?? const <core.VisibleTile>[])
            if (_lifted[piece.id]?.picture case final picture?) (piece.transform, picture),
      ], dark),
      pose: _floatingOf(selection, const []).pose,
      stretch: (selection.stretch?.x ?? 1, selection.stretch?.y ?? 1),
    );
  }

  bool _paintUnderTexture(ui.Canvas canvas, FrameOut frame, double ratio) {
    final texture = vello!;
    final kept = texture.keptByTexture;
    final shown = _shownGlow = _glowOn(texture, frame);
    canvas.save();
    if (kept != null) canvas.clipRect(kept, doAntiAlias: false);
    paintGlow(canvas, shown.under);
    canvas.restore();
    if (kept == null) return false;
    final dark = _isFloatingDarkPaper(frame);
    final inks = [
      for (final tile in frame.tiles)
        if (_pictures[tile.id] case final picture?) (tile.transform, picture),
    ];
    var rendered = false;
    for (final edge in [
      ui.Rect.fromLTRB(0, 0, viewport.width, kept.top),
      ui.Rect.fromLTRB(0, kept.bottom, viewport.width, viewport.height),
      ui.Rect.fromLTRB(0, kept.top, kept.left, kept.bottom),
      ui.Rect.fromLTRB(kept.right, kept.top, viewport.width, kept.bottom),
    ]) {
      if (edge.isEmpty) continue;
      final region = ui.Rect.fromLTRB(
        (edge.left * ratio).roundToDouble(),
        (edge.top * ratio).roundToDouble(),
        (edge.right * ratio).roundToDouble(),
        (edge.bottom * ratio).roundToDouble(),
      );
      final ink = ScreenInk(viewport, ratio, maxPixels: 1 << 26, maxRuns: 1 << 22, region: region);
      try {
        for (final (t, picture) in inks) {
          if (picture.inkFor(overlap, dark) case final content?) {
            ink.add(canvas, content, (a: t.scale, b: 0.0, c: 0.0, d: t.scale, x: t.translateX, y: t.translateY));
          }
        }
        ink.flush(canvas);
      } on ScreenInkBudgetExceeded {
        continue;
      }
      rendered |= ink.rendered;
    }
    return rendered;
  }

  void _drawFloating(VelloCanvas canvas, {required bool darkPaper}) {
    void paint(_RetainedInk? content) {
      final ink = content?.inkFor(overlap, darkPaper);
      if (ink == null) {
        canvas.refused ??= 'missing floating ink';
        return;
      }
      canvas.drawInk(ink);
    }

    if (_floatingMesh case final mesh?) {
      paint(mesh);
    } else if (_pieces case final pieces?) {
      for (final piece in pieces) {
        _withTransform(canvas, piece.transform, () => paint(_lifted[piece.id]?.picture));
      }
    }
  }

  void _paintSceneOutline(VelloCanvas canvas, Float32List outline, double ratio) {
    if (outline.length < 4) {
      _outlineImage?.image.dispose();
      _outlineImage = null;
      return;
    }
    final key = outline.join(',');
    var cached = _outlineImage;
    if (cached == null || cached.outline != key || cached.ratio != ratio || cached.viewport != viewport) {
      final path = _selectionOutline(outline);
      final bounds = path.getBounds().inflate(2).intersect(ui.Offset.zero & viewport);
      if (bounds.isEmpty) return;
      final x = (bounds.left * ratio).floor();
      final y = (bounds.top * ratio).floor();
      final width = (bounds.right * ratio).ceil() - x;
      final height = (bounds.bottom * ratio).ceil() - y;
      final rect = ui.Rect.fromLTWH(x / ratio, y / ratio, width / ratio, height / ratio);
      final recorder = ui.PictureRecorder();
      _paintSelectionOutline(
        ui.Canvas(recorder)
          ..scale(ratio)
          ..translate(-rect.left, -rect.top),
        outline,
      );
      final picture = recorder.endRecording();
      final image = picture.toImageSync(width, height);
      picture.dispose();
      cached?.image.dispose();
      cached = (outline: key, ratio: ratio, viewport: viewport, rect: rect, image: image);
      _outlineImage = cached;
    }
    canvas.drawImageRect(
      cached.image,
      ui.Rect.fromLTWH(0, 0, cached.image.width.toDouble(), cached.image.height.toDouble()),
      cached.rect,
      ui.Paint(),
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
      _lastInkPath = InkPresentationPath.unknown;
      return;
    }
    _lastInkPath = switch (path) {
      VelloPresentationPath.gpuDirect => InkPresentationPath.gpuDirect,
      VelloPresentationPath.gpuReadback => InkPresentationPath.gpuReadback,
      VelloPresentationPath.cpuReadback => InkPresentationPath.cpuReadback,
      VelloPresentationPath.mixed => InkPresentationPath.mixed,
      VelloPresentationPath.unavailable => InkPresentationPath.unknown,
    };
  }

  void _paintPages(
    ui.Canvas canvas,
    FrameOut frame,
    double? pixelRatio, {
    bool readyInk = false,
    void Function(ui.Canvas, PageFrameOut, bool)? onInk,
    ui.Canvas? over,
  }) {
    final viewportRect = viewport.width > 0 && viewport.height > 0 ? ui.Offset.zero & viewport : null;
    final interim = vello?.moving ?? false;
    void paintInk(ui.Canvas canvas, PageFrameOut page, bool dark) {
      if (onInk != null) {
        onInk(canvas, page, dark);
      } else if (readyInk) {
        for (final tile in page.tiles) {
          _withTransform(canvas, tile.transform, () => vello!.paint(canvas, tile, pixelRatio!, interim: interim));
        }
      } else {
        final scene = canvas as VelloCanvas;
        _paintTiles(scene, page.tiles, darkPaper: dark);
        _paintActive(scene, page.activeMesh, page.activeStyle, page.activeTransform, darkPaper: dark);
      }
    }

    if (viewportRect != null) {
      canvas.drawRect(viewportRect, ui.Paint()..color = deskColor);
    }

    for (final page in frame.pages) {
      if (!page.hasOverflow && page.activeTransform == null) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      canvas.saveLayer(viewportRect, ui.Paint()..color = Colors.white.withValues(alpha: 0.32));
      _paintEmbeds(canvas, page.pinnedEmbeds, shadows: false);
      paintInk(canvas, page, dark);
      canvas.restore();
      if (over == null || over == canvas) continue;
      final [left, top, right, bottom] = page.rectScreen;
      for (final live in page.pinnedEmbeds.where((embed) => livePages.contains(embed.id))) {
        over
          ..save()
          ..clipRRect(live.card(viewport))
          ..clipRect(ui.Rect.fromLTRB(left, top, right, bottom), clipOp: ui.ClipOp.difference)
          ..saveLayer(viewportRect, ui.Paint()..color = Colors.white.withValues(alpha: 0.32));
        paintInk(over, page, dark);
        over
          ..restore()
          ..restore();
      }
    }

    for (final page in frame.pages) {
      final r = page.rectScreen;
      if (r.length != 4) continue;
      final rect = ui.Rect.fromLTRB(r[0], r[1], r[2], r[3]);
      if (rect.isEmpty) continue;
      final dark = isDarkPaper(page.paper.paperColor);

      canvas.drawRect(rect.translate(0, 2.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.07));
      canvas.drawRect(rect.translate(0, 1.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.05));
      if (roundEmbeds) {
        for (final embed in page.pinnedEmbeds.where((embed) => !embed.text)) {
          paintCardShadow(canvas, embed.card(viewport), viewport);
        }
      }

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
      if (over == null || over == canvas) {
        paintInk(canvas, page, dark);
      } else {
        over
          ..save()
          ..clipRect(rect);
        paintInk(over, page, dark);
        over.restore();
      }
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

  static bool _fitsImage(ui.Size size, double ratio) {
    final width = (size.width * ratio).ceil();
    final height = (size.height * ratio).ceil();
    return width <= 8191 && height <= 8191 && width * height <= 1 << 24;
  }

  void relieve() {
    texts.relieve();
    screenUpload.invalidate();
    _outlineImage?.image.dispose();
    _outlineImage = null;
  }

  void _lift(List<core.VisibleTile> tiles, Float32List pivot, {required bool darkPaper}) {
    _dropFloating();
    _pieces = [
      for (final tile in tiles)
        core.VisibleTile(
          id: tile.id,
          bounds: tile.bounds,
          contentGeneration: tile.contentGeneration,
          transform: core.Transform(
            scale: tile.transform.scale,
            translateX: tile.transform.translateX - pivot[0],
            translateY: tile.transform.translateY - pivot[1],
          ),
        ),
    ];
    for (final tile in tiles) {
      final picture = _pictures.remove(tile.id);
      final retained = _retained.remove(tile.id);
      if (retained != null) _retainedDirty = true;
      if (picture == null) continue;
      _lifted[tile.id] = (picture: picture, retained: retained);
    }
  }

  @visibleForTesting
  int get debugImageBytes => screenUpload.imageBytes;

  static VelloFloating _floatingOf(SelectionOut selection, List<core.VisibleTile> pieces) {
    final SelectionOut(:pivot, :moved, :bounds, scale: k) = selection;
    final at = ui.Offset(pivot[0] + moved[0], pivot[1] + moved[1]);
    return VelloFloating(
      pieces,
      at: at,
      angle: selection.angle,
      scale: k,
      stretch: selection.stretch,
      box: bounds.length != 4
          ? ui.Rect.zero
          : ui.Rect.fromLTRB((bounds[0] - at.dx) / k, (bounds[1] - at.dy) / k, (bounds[2] - at.dx) / k, (bounds[3] - at.dy) / k),
    );
  }

  void _dropFloating() {
    _pieces = null;
    _floatingMesh = null;
    if (_lifted.isNotEmpty) _retainedDirty = true;
    _lifted.clear();
  }

  void paintSelectionBox(ui.Canvas canvas, ui.Rect box, double angle, {required bool turns}) {
    final center = box.center;
    final away = viewport.center(ui.Offset.zero) - center;
    final (sin, cos) = (math.sin(angle), math.cos(angle));
    canvas
      ..save()
      ..translate(center.dx, center.dy)
      ..rotate(angle)
      ..translate(-center.dx, -center.dy);
    _dashed(
      canvas,
      [box.topLeft, box.topRight, box.bottomRight, box.bottomLeft],
      center + ui.Offset(cos * away.dx + sin * away.dy, cos * away.dy - sin * away.dx),
      1,
    );
    if (turns) {
      final top = rotateHandle(box).center;
      canvas.drawLine(
        box.topCenter,
        top,
        ui.Paint()
          ..color = selectionColor
          ..strokeWidth = 1.5,
      );
      _handle(canvas, top, 16, Icons.rotate_right);
    }
    _handle(canvas, center, 16, Icons.open_with);
    canvas.restore();
  }

  void _paintEmbeds(ui.Canvas canvas, List<EmbedFrame> frames, {bool shadows = true}) {
    for (final (index, frame) in frames.indexed) {
      if (frame.text) {
        if (index == 0 || !frames[index - 1].text) {
          _paintTexts(canvas, [for (final next in frames.skip(index).takeWhile((next) => next.text)) if (next.id != texts.typed) next]);
        }
        continue;
      }
      final rect = frame.pictureRect;
      final card = frame.card(viewport);
      if (roundEmbeds && shadows) paintCardShadow(canvas, card, viewport);
      canvas.save();
      if (roundEmbeds) canvas.clipRRect(card);
      if (canvas is VelloCanvas && canvas.completeFrame && (frame.damaged || embeds.failed(frame.picture))) {
        _paintSceneDamaged(canvas, rect, frame.picture);
      } else {
        embeds.paint(canvas, rect, frame.picture, damaged: frame.damaged, pixelRatio: pixelRatio);
      }
      canvas.restore();
    }
  }

  void _paintTexts(ui.Canvas canvas, List<EmbedFrame> frames) {
    if (canvas is! VelloCanvas) return texts.paint(canvas, frames, viewport, pixelRatio);
    if (!canvas.completeFrame) {
      canvas.refused ??= 'text';
      return;
    }
    if (frames.isEmpty) return;
    final (width, height) = (canvas.width, canvas.height);
    final key = [width, height, for (final frame in frames) '${frame.id} ${frame.textStamp} ${frame.pageWidth} ${frame.rect}'].join(',');
    final image = _textImages[key] = _textImages.remove(key) ?? texts.picture(frames, viewport, width, height);
    canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), ui.Offset.zero & viewport, ui.Paint());
  }

  void _paintSceneDamaged(VelloCanvas canvas, ui.Rect rect, int assetId) {
    if (rect.isEmpty) return;
    canvas.drawRect(rect, ui.Paint()..color = BrandTokens.light.sheetPlain);
    final width = math.min(rect.width, 240.0);
    final height = math.min(rect.height, 240.0);
    final scale = math.min(pixelRatio, 2.0);
    final key = (width, height, scale, assetId < 0);
    final image = _damagedImages.remove(key) ?? _rasterDamaged(assetId, width, height, scale);
    _damagedImages[key] = image;
    canvas.drawImageRect(
      image,
      ui.Rect.fromLTWH(0, 0, width * scale, height * scale),
      ui.Rect.fromCenter(center: rect.center, width: width, height: height),
      ui.Paint(),
    );
  }

  ui.Image _rasterDamaged(int assetId, double width, double height, double scale) {
    final recorder = ui.PictureRecorder();
    embeds.paint(
      ui.Canvas(recorder)..scale(scale),
      ui.Rect.fromLTWH(0, 0, width, height),
      assetId,
      damaged: true,
      pixelRatio: scale,
    );
    final picture = recorder.endRecording();
    final image = picture.toImageSync((width * scale).ceil(), (height * scale).ceil());
    picture.dispose();
    return image;
  }

  static ui.Path _selectionOutline(Float32List outline) {
    final path = ui.Path()
      ..fillType = ui.PathFillType.evenOdd
      ..moveTo(outline[0], outline[1]);
    for (var i = 2; i + 1 < outline.length; i += 2) {
      path.lineTo(outline[i], outline[i + 1]);
    }
    return path..close();
  }

  void _paintSelectionOutline(ui.Canvas canvas, Float32List outline) {
    canvas.drawPath(_selectionOutline(outline), ui.Paint()..color = selectionColor.withValues(alpha: 0.05));
    _dashed(
      canvas,
      [for (var i = 0; i + 1 < outline.length; i += 2) ui.Offset(outline[i], outline[i + 1])],
      viewport.center(ui.Offset.zero),
      1,
    );
  }

  void _dashed(ui.Canvas canvas, List<ui.Offset> corners, ui.Offset middle, double scale) {
    final reach = viewport.bottomRight(ui.Offset.zero).distance / 2 / scale + 13;
    final period = math.max(13.0, 1 / scale);
    final dashes = ui.Path();
    var walked = 0.0;
    var atCorner = false;
    for (final (i, from) in corners.indexed) {
      final to = corners[(i + 1) % corners.length];
      final length = (to - from).distance;
      if (length == 0) continue;
      final along = (to - from) / length;
      final across = ui.Offset(-along.dy, along.dx);
      final away = from - middle;
      final aside = away.dx * across.dx + away.dy * across.dy;
      final nearest = middle + across * aside;
      final corner = away.dx * along.dx + away.dy * along.dy;
      final start = math.max(corner, -reach);
      final end = math.min(corner + length, reach);
      final continues = atCorner;
      atCorner = false;
      if (aside.abs() < reach) {
        for (var d = start - (walked + start - corner) % period; d < end; d += period) {
          final stop = math.min(d + period * 7 / 13, end);
          if (stop <= start) continue;
          final first = nearest + along * math.max(d, start);
          final last = nearest + along * stop;
          if (d > start || !continues) dashes.moveTo(first.dx, first.dy);
          dashes.lineTo(last.dx, last.dy);
          atCorner = stop == corner + length;
        }
      }
      walked += length;
    }
    canvas.drawPath(
      dashes,
      ui.Paint()
        ..color = selectionColor
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  static final _icons = <IconData, TextPainter>{};

  static void _handle(ui.Canvas canvas, ui.Offset at, double radius, IconData? icon) {
    canvas.drawCircle(at, radius, ui.Paint()..color = Colors.white);
    canvas.drawCircle(
      at,
      radius,
      ui.Paint()
        ..color = selectionColor
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    if (icon == null) return;
    final text = _icons.putIfAbsent(
      icon,
      () => TextPainter(
        text: TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: 18, color: selectionColor),
        ),
        textDirection: TextDirection.ltr,
      )..layout(),
    );
    text.paint(canvas, at - ui.Offset(text.width / 2, text.height / 2));
  }

  void _alive() {
    if (_disposed) throw StateError('a disposed presenter was given a frame');
  }

  @override
  void dispose() {
    _disposed = true;
    embeds.removeListener(invalidateScreen);
    _screenAbove?.dispose();
    _screenAbove = null;
    _over?.dispose();
    _over = null;
    vello?.onRetainedLost = null;
    vello?.dispose();
    composer?.dispose();
    _outlineImage?.image.dispose();
    _outlineImage = null;
    for (final image in _damagedImages.values) {
      image.dispose();
    }
    _damagedImages.clear();
    for (final image in _textImages.values) {
      image.dispose();
    }
    _textImages.clear();
    texts.dispose();
    screenUpload.dispose();
    if (_ownsEmbeds) embeds.dispose();
    _dropFloating();
    relieve();
    _pictures.clear();
    _retained.clear();
    _lastAcked.clear();
    onRetainedAcks?.call(const []);
  }

  void _withTransform(ui.Canvas canvas, core.Transform transform, void Function() draw) {
    canvas.save();
    canvas.translate(transform.translateX, transform.translateY);
    canvas.scale(transform.scale);
    draw();
    canvas.restore();
  }
}

const selectionRotateHandle = 40.0;

ui.Rect moveHandle(ui.Rect box) => ui.Rect.fromCenter(center: box.center, width: 48, height: 48);

ui.Rect rotateHandle(ui.Rect box) =>
    ui.Rect.fromCenter(center: box.topCenter.translate(0, -selectionRotateHandle), width: 48, height: 48);

void paintGlow(ui.Canvas canvas, List<Glow> glow) {
  final darkened = <ui.Color, int>{};
  for (final (_, paths) in glow) {
    for (final (_, paint) in paths) {
      if (paint.blendMode == ui.BlendMode.darken) darkened.update(paint.color, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  darkened.removeWhere((_, n) => n == 1);
  void draw(bool Function(ui.Paint) wanted, ui.Paint Function(ui.Paint) paintFor) {
    for (final (transform, paths) in glow) {
      canvas
        ..save()
        ..translate(transform.translateX, transform.translateY)
        ..scale(transform.scale);
      for (final (path, paint) in paths) {
        if (wanted(paint)) canvas.drawPath(path, paintFor(paint));
      }
      canvas.restore();
    }
  }

  bool together(ui.Paint paint) => paint.blendMode == ui.BlendMode.darken && darkened.containsKey(paint.color);
  draw((paint) => !together(paint), (paint) => paint);
  for (final color in darkened.keys) {
    final flat = ui.Paint()..color = color;
    canvas.saveLayer(null, ui.Paint()..blendMode = ui.BlendMode.darken);
    draw((paint) => together(paint) && paint.color == color, (_) => flat);
    canvas.restore();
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
  CanvasPainter(
    this.frame,
    this.presenter, {
    this.recording,
    this.presentedFrame,
    this.onGoToEmbed,
    this.textDirection,
    this.textOf,
  });

  final FrameOut frame;
  final FramePresenter presenter;
  final String? Function(EmbedFrame embed)? textOf;
  final ui.Picture? recording;
  final FrameOut? presentedFrame;
  final void Function(EmbedListItem)? onGoToEmbed;
  final ui.TextDirection? textDirection;

  List<EmbedFrame> get _pinned => (presentedFrame ?? frame).pinned;

  @override
  SemanticsBuilderCallback? get semanticsBuilder {
    final onGoTo = onGoToEmbed;
    final direction = textDirection;
    if (onGoTo == null || direction == null) return null;
    return (size) {
      final frames = _pinned;
      if (frames.isEmpty) return [];
      final items = {for (final item in listEmbeds()) item.id: item};
      final result = <CustomPainterSemantics>[];
      for (final embed in frames) {
        final item = items[embed.id];
        if (item == null) continue;
        final rect = embed.pictureRect.intersect(ui.Offset.zero & size);
        if (rect.isEmpty) continue;
        final place = item.pageIndex == null ? 'on the canvas' : 'page ${item.pageIndex! + 1}';
        result.add(
          CustomPainterSemantics(
            rect: rect,
            properties: SemanticsProperties(
              image: !embed.text,
              label: embed.text ? textOf?.call(embed) : '${item.kind.title}, ${item.name}, pinned, $place',
              textDirection: direction,
              selected: embed.selected,
              onTap: () => onGoTo(item),
            ),
          ),
        );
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

  static const _framesUntilDescribed = 4;
  int _steady = 0;

  @override
  bool shouldRebuildSemantics(CanvasPainter oldDelegate) {
    _steady = _looksLike(oldDelegate) ? oldDelegate._steady + 1 : 0;
    return _steady == _framesUntilDescribed;
  }

  bool _looksLike(CanvasPainter other) {
    final (now, before) = (_pinned, other._pinned);
    return textDirection == other.textDirection && now.length == before.length && now.indexed.every((entry) {
      final (embed, old) = (entry.$2, before[entry.$1]);
      return embed.id == old.id && embed.name == old.name && embed.textStamp == old.textStamp &&
          embed.selected == old.selected && embed.pictureRect == old.pictureRect;
    });
  }
}

class _RetainedInk {
  _RetainedInk(this.mesh, this.styles);

  final Mesh mesh;
  final List<core.StyleRun>? styles;
  ({HighlighterOverlap overlap, bool darkPaper, VelloInk? ink})? _converted;
  (VelloInk, List<(ui.Path, ui.Paint)>)? _highlighters;

  VelloInk? inkFor(HighlighterOverlap overlap, bool darkPaper) {
    final converted = _converted;
    if (converted != null && converted.overlap == overlap && converted.darkPaper == darkPaper) {
      return converted.ink;
    }
    final ink = VelloInk.of(mesh, styles, overlap: overlap, darkPaper: darkPaper, frame: true);
    _converted = (overlap: overlap, darkPaper: darkPaper, ink: ink);
    return ink;
  }

  List<(ui.Path, ui.Paint)> highlightersFor(HighlighterOverlap overlap, bool darkPaper) {
    if (styles?.any((run) => run.isHighlighter) != true) return const [];
    final ink = inkFor(overlap, darkPaper);
    if (ink == null) return const [];
    final kept = _highlighters;
    if (kept != null && identical(kept.$1, ink)) return kept.$2;
    final paths = ink.highlighterPaths();
    _highlighters = (ink, paths);
    return paths;
  }
}
