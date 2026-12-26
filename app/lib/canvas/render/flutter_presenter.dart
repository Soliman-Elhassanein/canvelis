import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals, setEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'edge_slices.dart';
import 'embed_images.dart';
import 'frame_presenter.dart';
import 'paper_painter.dart';
import 'vello_compose.dart';
import 'vello_screen_ink.dart';
import 'vello_screen_upload.dart';
import 'vello_tiles.dart';
import 'vello_texture.dart' show DirectVelloTiles;
import 'pinned_card.dart';
import 'raised_cards.dart';
import 'text_boxes.dart';
import '../../settings.dart';
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../src/rust/stroke.dart';
import '../../theme/brand.dart';

export 'highlighter.dart' show highlighterInk, highlighterStrength;
export 'vello_tiles.dart' show Glow;
export 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;

typedef _Inks = List<(core.Transform, _RetainedInk)>;

typedef _Sheet = ({ui.Rect? page, bool dark, _Inks inks});

typedef _Live = ({ui.Rect? page, bool dark, core.Transform transform, _RetainedInk ink});

typedef _OnInk = void Function(ui.Canvas canvas, PageFrameOut page, List<core.VisibleTile> tiles, bool dark, {bool isDesk});

typedef _ShownGlow = ({List<Glow> floating, InkPose pose, (double, double) stretch});

class TilePictures implements FramePresenter, ScreenFramePresenter, ScreenStyle, LayeredPresenter, InkPathReporter {
  TilePictures({
    EmbedImages? embeds,
    this.vello,
    this.composer,
    this.onRetainedAcks,
    ScreenUpload? screenUpload,
  }) : _ownsEmbeds = embeds == null,
       embeds = embeds ?? EmbedImages((id) => imageAssetBytes(assetId: id)),
       screenUpload = screenUpload ?? ScreenUpload(const BridgeCompositor(preferGpu: false)) {
    this.embeds.addListener(invalidateScreen);
    if (onRetainedAcks != null) {
      vello?.onRetainedLost = _onVelloRetainedLost;
    }
  }

  final VelloTiles? vello;
  final VelloComposer? composer;
  final ScreenUpload screenUpload;
  final void Function(List<RetainedTileAck>)? onRetainedAcks;
  final EmbedImages embeds;
  final bool _ownsEmbeds;
  late final texts = TextBoxes(memory: embeds.memory);
  final _textImages = <String, ui.Image>{};
  @override
  double pixelRatio = 1;
  bool _disposed = false;

  final Map<BigInt, _RetainedInk> _pictures = {};
  final _loose = Expando<_RetainedInk>();
  final _above = <void Function(ui.Canvas)>[];
  final _between = <void Function(ui.Canvas)>[];
  final _raised = RaisedCards();
  bool _raisedDeferred = false;
  final _beforeAdded = Expando<_RetainedInk>();
  Map<BigInt, _RetainedInk?> _pictureShows = const {};
  List<ui.Rect> _cardsPastEdges = const [];
  ui.Picture? _screenAbove;
  ui.Picture? _patchPicture;
  (ui.Rect, InkMark?, int?, Size, double, HighlighterOverlap)? _patchKey;

  ui.Rect? get _patch => switch (vello) {
    DirectVelloTiles(:final texture) => texture?.patch,
    _ => null,
  };

  final _edges = EdgeSlices();
  Map<BigInt, bool> _edgesDark = const {};

  void _dropPatch() {
    _patchPicture?.dispose();
    _patchPicture = null;
    _patchKey = null;
  }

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
        if (embed.inkFrom == null && embed.card(viewport).outerRect.overlaps(card.outerRect)) embed,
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
  bool _inkLost = false;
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
  int debugFaintLayers = 0;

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

  @visibleForTesting
  int get raisedGroups => _raised.lastGroups;

  @visibleForTesting
  int get raisedRecordings => _raised.recordings;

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
      if (tile.addedMesh case final added? when tile.addedAfter != 0) _beforeAdded[added] = _pictures[tile.id];
      _pictures[tile.id] = _RetainedInk(mesh, tile.changedStyles, box: _ownBox(tile));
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
    _inkLost = true;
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

  List<(List<core.VisibleTile>, bool, ui.Rect?)> _sheets = [];
  List<core.VisibleTile>? _lastPieces;
  List<core.VisibleTile> _committed = const [];
  List<PageGlow> _glow = const [];
  VelloStyle? _style;
  InkPages _places = noPages;
  bool _floatingDark = false;

  void _updateVello(VelloTiles vello, FrameOut frame, bool same) {
    if (!same) {
      _places = (
        rects: [for (final page in frame.pages) _rectOf(page)],
        of: {
          for (final (i, page) in frame.pages.indexed)
            for (final tile in page.tiles) tile.id: i,
        },
      );
      final dark = <BigInt>{
        for (final (tiles, tinted, _) in _sheets)
          if (tinted) for (final tile in tiles) tile.id,
        if (_floatingDark) for (final piece in _pieces ?? const <core.VisibleTile>[]) piece.id,
      };
      _style = VelloStyle(overlap: overlap, darkPaper: dark);
      _committed = [
        for (final (tiles, _, _) in _sheets)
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
      ];
    }
    final rested = frame.rested;
    vello.showView(
      frame.viewRevision,
      rested: rested == null ? null : (rested.x, rested.y, rested.xx, rested.xy, rested.yx, rested.yy),
      mark: frame.mark,
      pages: _places,
    );
    final live = _liveOf(frame);
    final stroke = live == null ? null : core.VisibleTile(
      id: VelloTiles.liveId,
      transform: live.transform,
      changedMesh: live.ink.mesh,
      changedStyles: live.ink.styles,
      bounds: _noBounds,
    );
    final darkStroke = live?.dark == true;
    if (vello is DirectVelloTiles) {
      vello.changed = frame.changed;
      vello.update(_committed, pixelRatio, style: _style!, stroke: stroke, darkStroke: darkStroke);
      return;
    }
    final style = darkStroke
        ? VelloStyle(overlap: overlap, darkPaper: {..._style!.darkPaper, VelloTiles.liveId})
        : _style!;
    vello.update(stroke == null ? _committed : [..._committed, stroke], pixelRatio, style: style);
  }

  @override
  void update(FrameOut frame) {
    _alive();
    final lost = _inkLost;
    _inkLost = false;
    _lastGlow = _shownGlow;
    _shownGlow = null;
    _lastInkPath = InkPresentationPath.unknown;
    _lastCompositionPath = CompositionPresentationPath.unknown;
    final clean = _lastChangedMeshTiles == 0;
    _lastChangedMeshTiles = 0;
    final selection = frame.selection;
    _lastSelectionDropped = selection == null || selection.pivot.isEmpty;
    if (selection == null || selection.pivot.isEmpty || !selection.hasInk) {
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
    final sheets = [
      if (frame.spaceKind == SpaceKind.infinite)
        (frame.tiles, frame.infinitePaper != null && isDarkPaper(frame.infinitePaper!.paperColor), null),
      for (final page in frame.pages) (page.tiles, isDarkPaper(page.paper.paperColor), _rectOf(page)),
    ];
    final floatingDark = _isFloatingDarkPaper(frame);
    final retained = clean && !lost && (vello == null || _style != null) &&
        identical(_pieces, _lastPieces) && _floatingDark == floatingDark && (_style?.overlap ?? overlap) == overlap;
    final previous = _sheets;
    final same = retained && listEquals(previous, sheets);
    final changed = [
      if (!same)
        for (final (i, sheet) in sheets.indexed)
          if (!retained || i >= previous.length || previous[i] != sheet) sheet,
    ];
    _sheets = sheets;
    _floatingDark = floatingDark;
    _lastPieces = _pieces;
    for (final (tiles, _, _) in changed) {
      for (final tile in tiles) {
        if (tile.changedMesh != null) _lastChangedMeshTiles++;
      }
    }
    composer?.writing = frame.activeTransform != null || frame.pages.any((page) => page.activeTransform != null);
    if (vello case final vello?) {
      final pieces = _pieces;
      if (selection != null && selection.hasInk && selection.bounds.length == 4) vello.prepareFloating();
      vello.floating = pieces == null || selection == null || selection.pivot.length != 2 || selection.moved.length != 2
          ? null
          : _floatingOf(selection, pieces);
      _updateVello(vello, frame, same);
      if (_patchPicture != null && (_patch == null || frame.changed != null || _lastChangedMeshTiles != 0)) {
        _dropPatch();
      }
      if (frame.changed != null) _edges.clear();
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
    if (same) {
      vello?.glow = _glow;
      _syncRetainedAcks();
      return;
    }
    for (final (tiles, dark, _) in changed) {
      _recordTileList(tiles, darkPaper: dark);
    }
    if (vello != null) {
      _glow = [for (final sheet in _sheetsOf(frame)) (sheet.page, _glowOf(sheet.inks, sheet.dark))];
      vello?.glow = _glow;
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
  bool settled(FrameOut frame) =>
      !_inkLost && !(vello?.moving ?? false) && (texts.sharp || !frame.pinned.any((embed) => embed.text));

  @override
  List<Object?> get ownInputs => [
    pixelRatio, deskColor, pageWidthMm, pageHeightMm, texts.typed,
    for (final MapEntry(:key, :value) in assets.entries) ...[key, value],
  ];

  @override
  void invalidateScreen() {
    _dropPatch();
    _raised.clear();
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
    _between.clear();
    _cardsPastEdges = const [];
    _screenAbove?.dispose();
    _screenAbove = null;
    _over?.dispose();
    _over = null;
    final upload = screenUpload;
    final v = vello;
    v?.beginScreen();
    if (v case DirectVelloTiles(:final texture?)) texture.openings = _raisedLive(frame.pinned);
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final floating = _hasFloatingInk(frame);
    final live = _liveOf(frame);
    final activeTile = live == null
        ? null
        : core.VisibleTile(id: VelloTiles.liveId, transform: live.transform, bounds: _noBounds);
    final committed = _tilesOf(frame);
    final covers = committed.isNotEmpty && v?.coversCommittedWithTexture == true;
    final moving = v?.moving ?? false;
    final hasRaised = RaisedCards.hasRaised(frame);
    _raisedDeferred = false;
    _pictureShows = {
      if (hasRaised && covers)
        for (final piece in v!.addedInk.reversed) piece.id: _beforeAdded[piece.addedMesh!],
    };
    _raised.beginFrame(
      frame,
      coversTexture: covers,
      textureMoved: v?.pictureMoved != null,
      hasAddedInk: v?.addedInk.isNotEmpty ?? false,
    );
    bool ready(core.VisibleTile tile) =>
        _pictures.containsKey(tile.id) && v?.canPaint(tile, ratio, interim: moving) == true;
    if ((infinite || covers || floating || activeTile == null && (composer == null || livePages.isNotEmpty)) &&
        (!floating || v?.canPaintFloating == true) &&
        (deviceAligned || v?.directEligible != true) &&
        committed.every(ready) &&
        (activeTile == null || v?.canPaint(activeTile, ratio) == true)) {
      screenFrame = frame;
      if (covers || floating) {
        upload.invalidate();
        _paintReadyScreen(canvas, frame, ratio, activeTile: activeTile, selectionChrome: selectionChrome);
        _over = _takeOver();
      } else {
        final recorder = ui.PictureRecorder();
        _paintReadyScreen(ui.Canvas(recorder), frame, ratio, activeTile: activeTile, selectionChrome: selectionChrome);
        final picture = recorder.endRecording();
        upload.hold(frame, picture, over: _takeOver(), ink: lastInkPath, composition: lastCompositionPath);
        canvas.drawPicture(picture);
      }
      return;
    }
    if (viewport.isEmpty || !ratio.isFinite || ratio <= 0) return;
    bool paintNow({required bool keepUpload, bool rough = false}) => _paintSyncScreen(canvas, frame, ratio, deviceAligned,
        keepUpload: keepUpload, selectionChrome: selectionChrome, rough: rough);
    if (infinite || covers || livePages.isNotEmpty || hasRaised) {
      if (!paintNow(keepUpload: false)) paintNow(keepUpload: false, rough: true);
      return;
    }
    final boundedRatio = math.min(
      ratio,
      math.min(8191 / math.max(viewport.width, viewport.height), 4094 / math.sqrt(viewport.width * viewport.height)),
    );
    final sceneCanvas = VelloCanvas(viewport, boundedRatio, upload.ids.idOf, completeFrame: true);
    _paintPages(sceneCanvas, frame, onInk: (_, page, tiles, dark, {isDesk = false}) {
      _paintTiles(sceneCanvas, tiles, darkPaper: dark);
      _paintActive(sceneCanvas, page.activeMesh, page.activeStyle, page.activeTransform, darkPaper: dark);
    });
    final selection = frame.selection;
    if (selection != null) {
      if (selectionChrome) _paintSceneOutline(sceneCanvas, selection.outline, boundedRatio);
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
    if (!exact && paintNow(keepUpload: true)) {
      return;
    }
    screenFrame = upload.shownFrame;
    if (upload.show(canvas)) {
      if (!exact) v?.markScreenImperfect();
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
      paintNow(keepUpload: true, rough: true);
    }
  }

  bool _paintSyncScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio,
    bool deviceAligned, {
    required bool keepUpload,
    required bool selectionChrome,
    bool rough = false,
    int? maxPixels,
    int? maxRuns,
  }) {
    final upload = screenUpload;
    final cache = vello;
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final floating = _hasFloatingInk(frame);
    final directFloating = floating && cache?.canPaintFloating == true;
    final committed = _tilesOf(frame);
    final direct = committed.isNotEmpty && deviceAligned && cache?.coversCommittedWithTexture == true;
    final recorder = ui.PictureRecorder();
    final base = ui.Canvas(recorder);
    final under = _overPages(base);
    final inkRecorder = direct ? ui.PictureRecorder() : null;
    final output = inkRecorder == null ? under : ui.Canvas(inkRecorder);
    final ink = rough
        ? _roughInk(ratio, ui.Offset.zero & viewport)
        : ScreenInk(viewport, ratio, maxPixels: maxPixels ?? 1 << 21, maxRuns: maxRuns ?? 1 << 20);
    var composed = false;
    var edges = false;

    void add(ui.Canvas canvas, VelloInk? content, core.Transform t) {
      if (content == null) return;
      ink.add(canvas, content, _placed(t, _still));
    }

    final interim = rough || cache?.moving == true;
    bool cached(core.VisibleTile tile) =>
        cache != null && !cache.coversCommittedWithTexture && cache.canPaint(tile, ratio, interim: interim);

    void tiles(ui.Canvas canvas, List<core.VisibleTile> items, bool dark) {
      if (rough) {
        _paintRough(canvas, ink, [
          for (final tile in items)
            if (!cached(tile))
              if (_pictures[tile.id] case final picture?) (tile.transform, picture),
        ], dark);
        items = items.where(cached).toList();
      }
      for (final tile in items) {
        if (cached(tile)) {
          ink.flush(canvas);
          _withTransform(canvas, tile.transform, () => cache!.paint(canvas, tile, ratio, interim: interim));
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

    if (rough && !direct) cache?.markScreenImperfect();
    try {
      if (infinite) {
        final paper = frame.infinitePaper;
        final dark = paper != null && isDarkPaper(paper.paperColor);
        void background(ui.Canvas canvas) {
          if (paper != null) {
            paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
          }
          _paintEmbeds(canvas, _baseEmbeds(frame.pinnedEmbeds));
        }

        composed = _composed(base, ratio, background);
        if (!composed) background(base);
        if (!direct) {
          final raised = RaisedCards.hasRaisedIn(frame.pinnedEmbeds);
          _aroundRaisedLive(under, frame.pinnedEmbeds, () {
            tiles(under, frame.tiles, dark);
            if (raised) ink.flush(under);
          });
          if (raised) {
            _paintRaisedSheet(under, 0, frame.pinnedEmbeds, frame.tiles, dark, shadows: true, countGroups: true, paintPaper: _infinitePaperOf(frame));
          }
          active(under, frame.activeMesh, frame.activeStyle, frame.activeTransform, dark);
          ink.flush(under);
        }
      } else {
        _paintPages(
          base,
          frame,
          over: under,
          onInk: direct ? null : (canvas, page, shown, dark, {isDesk = false}) {
            _aroundRaisedLive(canvas, page.pinnedEmbeds, () {
              tiles(canvas, shown, dark);
              if (RaisedCards.hasRaisedIn(page.pinnedEmbeds)) ink.flush(canvas);
            });
            if (isDesk) {
              final raisedPast = _raisedPast(page);
              if (raisedPast.isNotEmpty) {
                _paintRaisedSheet(canvas, -(page.pageId.toInt() + 1), raisedPast, page.tiles, dark, shadows: false, countGroups: false);
              }
            } else if (RaisedCards.hasRaisedIn(page.pinnedEmbeds)) {
              _paintRaisedSheet(canvas, page.pageId.toInt() + 1, page.pinnedEmbeds, shown, dark, shadows: true, countGroups: true, clipTo: _rectOf(page), paintPaper: (canvas) => _paintPagePaper(canvas, page));
            }
            active(canvas, page.activeMesh, page.activeStyle, page.activeTransform, dark);
            ink.flush(canvas);
          },
        );
      }
      if (direct) {
        _aroundRaisedLive(under, frame.pinned, () => edges = _paintUnderTexture(under, frame, ratio));
        _queueRaisedBetween(frame);
        if (!infinite) _paintCardsPastEdges(frame, ratio);
        _paintAdded(output, frame, ratio);
        if (_liveOf(frame) case final live?) {
          _keepToPage(output, frame, live.page, past: _livePast(live), (canvas, _) {
            active(canvas, live.ink.mesh, live.ink.styles?.single, live.transform, live.dark);
            ink.flush(canvas);
          });
        }
        if (!infinite && directFloating) {
          _between.add((canvas) => _paintPageEdges(canvas, frame));
        } else if (!infinite) {
          _paintPageEdges(output, frame);
        }
      }
      if (frame.selection case final selection?) {
        if (selectionChrome && selection.outline.length >= 4) {
          paintSelectionOutline(output, selection.outline);
        }
        if (floating && !(direct && directFloating)) {
          _paintSyncFloating(output, frame, selection, ink, rough: rough);
          ink.flush(output);
        }
      }
    } on ScreenInkBudgetExceeded {
      for (final canvas in {base, under, output}) {
        canvas.restoreToCount(1);
      }
      if (!rough) {
        recorder.endRecording().dispose();
        inkRecorder?.endRecording().dispose();
        _takeOver()?.dispose();
        return false;
      }
    }
    if (direct && cache != null) {
      for (final tile in committed) {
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
    if (direct || rough) {
      if (!keepUpload) upload.invalidate();
      picture.dispose();
      _over = _takeOver();
    } else {
      upload.hold(frame, picture, over: _takeOver(), ink: lastInkPath, composition: lastCompositionPath, retire: !keepUpload);
    }
    if (!direct) _raised.pruneUnused();
    return true;
  }

  void _paintSyncFloating(ui.Canvas canvas, FrameOut frame, SelectionOut selection, ScreenInk ink, {required bool rough}) {
    if (selection.pivot.length != 2 || selection.moved.length != 2 || (_floatingMesh == null && _pieces == null)) {
      throw const ScreenInkBudgetExceeded();
    }
    final dark = _isFloatingDarkPaper(frame);
    final inks = _floatingInks;
    final pose = _floatingOf(selection, const []).pose;
    if (rough) return _paintRough(canvas, ink, inks, dark, pose: pose);
    for (final (local, content) in inks) {
      if (content.inkFor(overlap, dark) case final geometry?) ink.add(canvas, geometry, _placed(local, pose));
    }
  }

  static const InkPose _still = (0, 0, 1, 0, 0, 1);

  static InkPlacement _placed(core.Transform t, InkPose pose) {
    final (x, y, xx, xy, yx, yy) = pose;
    return (
      a: xx * t.scale,
      b: yx * t.scale,
      c: xy * t.scale,
      d: yy * t.scale,
      x: x + xx * t.translateX + xy * t.translateY,
      y: y + yx * t.translateX + yy * t.translateY,
    );
  }

  ScreenInk _roughInk(double ratio, ui.Rect part) {
    final rough = math.min(ratio, math.sqrt((1 << 21) * 0.75 / (viewport.width * viewport.height)));
    return ScreenInk(viewport, rough, maxPixels: 1 << 26, maxRuns: 1 << 26,
        region: ui.Rect.fromLTRB(part.left * rough, part.top * rough, part.right * rough, part.bottom * rough));
  }

  void _paintRough(ui.Canvas canvas, ScreenInk ink, List<(core.Transform, _RetainedInk)> inks, bool dark,
      {InkPose pose = _still}) {
    final (x, y, xx, xy, yx, yy) = pose;
    canvas
      ..save()
      ..transform(Matrix4(xx, yx, 0, 0, xy, yy, 0, 0, 0, 0, 1, 0, x, y, 0, 1).storage);
    paintGlow(canvas, [
      for (final (transform, paths) in _glowOf(inks, dark))
        (transform, [for (final mark in paths) if (mark.$2.blendMode != ui.BlendMode.srcOver) mark]),
    ]);
    canvas.restore();
    for (final (transform, picture) in inks) {
      if (picture.inkFor(overlap, dark) case final content?) {
        ink.add(canvas, content, _placed(transform, pose), blended: false);
      }
    }
    ink.flush(canvas);
  }

  List<(core.Transform, _RetainedInk)> get _floatingInks => [
    if (_floatingMesh case final mesh?)
      (_identity, mesh)
    else
      for (final piece in _pieces ?? const <core.VisibleTile>[])
        if (_lifted[piece.id]?.picture case final picture?) (piece.transform, picture),
  ];

  void _paintReadyScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio, {
    required core.VisibleTile? activeTile,
    bool selectionChrome = true,
  }) {
    final paper = frame.infinitePaper;
    void background(ui.Canvas canvas) {
      if (paper != null && !viewport.isEmpty) {
        paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern);
      }
      _paintEmbeds(canvas, _baseEmbeds(frame.pinnedEmbeds));
    }

    final infinite = frame.spaceKind == SpaceKind.infinite;
    final tiles = vello;
    final committed = _tilesOf(frame);
    final covers = committed.isNotEmpty && tiles?.coversCommittedWithTexture == true;
    void paintTiles(ui.Canvas canvas, List<core.VisibleTile> shown) {
      for (final tile in shown) {
        _withTransform(canvas, tile.transform, () => tiles?.paint(canvas, tile, ratio, interim: tiles.moving));
      }
    }

    void paintActive(ui.Canvas canvas) =>
        _withTransform(canvas, activeTile!.transform, () => tiles!.paint(canvas, activeTile, ratio));

    final composed = infinite && _composed(canvas, ratio, background);
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    if (infinite && !composed) background(canvas);
    final ink = _overPages(canvas);
    if (!infinite) {
      _paintPages(canvas, frame, over: ink, onInk: covers ? null : (canvas, page, shown, dark, {isDesk = false}) {
        _aroundRaisedLive(canvas, page.pinnedEmbeds, () => paintTiles(canvas, shown));
        if (isDesk) {
          final raisedPast = _raisedPast(page);
          if (raisedPast.isNotEmpty) {
            _paintRaisedSheet(canvas, -(page.pageId.toInt() + 1), raisedPast, page.tiles, dark, shadows: false, countGroups: false);
          }
        } else if (RaisedCards.hasRaisedIn(page.pinnedEmbeds)) {
          _paintRaisedSheet(canvas, page.pageId.toInt() + 1, page.pinnedEmbeds, shown, dark, shadows: true, countGroups: true, clipTo: _rectOf(page), paintPaper: (canvas) => _paintPagePaper(canvas, page));
        }
        if (activeTile != null && page.activeTransform != null) paintActive(canvas);
      });
    }
    var edges = false;
    if (covers || tiles?.canPaintFloating == true) {
      _aroundRaisedLive(ink, frame.pinned, () => edges = _paintUnderTexture(ink, frame, ratio));
    }
    if (tiles != null) {
      if (infinite || covers) _aroundRaisedLive(ink, frame.pinned, () => paintTiles(ink, committed));
      if (infinite && !covers && RaisedCards.hasRaisedIn(frame.pinnedEmbeds)) {
        final dark = paper != null && isDarkPaper(paper.paperColor);
        _paintRaisedSheet(ink, 0, frame.pinnedEmbeds, committed, dark, shadows: true, countGroups: true, paintPaper: _infinitePaperOf(frame));
      }
      if (covers) _queueRaisedBetween(frame);
      if (covers && !infinite) _paintCardsPastEdges(frame, ratio);
      if (tiles.addedInk.isNotEmpty) _above.add((canvas) => _paintAdded(canvas, frame, ratio));
      if (activeTile != null && (infinite || covers)) {
        final live = _liveOf(frame)!;
        if (tiles.leftToTexture) {
          _above.add((canvas) => _keepToPage(canvas, frame, live.page, past: _livePast(live), (canvas, _) => paintActive(canvas)));
        } else {
          paintActive(ink);
        }
      }
      if (covers && !infinite) (_hasFloatingInk(frame) ? _between : _above).add((canvas) => _paintPageEdges(canvas, frame));
      if (_hasFloatingInk(frame)) tiles.paintFloating();
    }
    if (frame.selection?.outline case final outline? when selectionChrome && outline.length >= 4) {
      void paint(ui.Canvas canvas) => paintSelectionOutline(canvas, outline);
      tiles?.leftToTexture == true ? _above.add(paint) : paint(ink);
    }
    _recordInkPath(
      hasInk: committed.isNotEmpty || activeTile != null || _hasFloatingInk(frame),
      composedPath: edges ? VelloPresentationPath.mixed : null,
    );
    if (!covers) _raised.pruneUnused();
  }

  @override
  bool get leftBetween => _between.isNotEmpty || (_shownGlow?.floating.isNotEmpty ?? false);

  @override
  void paintBetween(ui.Canvas canvas) {
    for (final paint in _between) {
      paint(canvas);
    }
    if (_raisedDeferred) {
      _raisedDeferred = false;
      _raised.pruneUnused();
    }
    if (_shownGlow case (:final floating, pose: (final x, final y, final xx, final xy, final yx, final yy), stretch: (final sx, final sy))?) {
      canvas.transform(Matrix4(xx / sx, yx / sx, 0, 0, xy / sy, yy / sy, 0, 0, 0, 0, 1, 0, x, y, 0, 1).storage);
      paintGlow(canvas, floating);
    }
  }

  static ui.Rect _rectOf(PageFrameOut page) {
    final [left, top, right, bottom] = page.rectScreen;
    return ui.Rect.fromLTRB(left, top, right, bottom);
  }

  static bool _within(ui.Rect inner, ui.Rect outer) =>
      inner.left >= outer.left && inner.top >= outer.top && inner.right <= outer.right && inner.bottom <= outer.bottom;

  static List<core.VisibleTile> _tilesOf(FrameOut frame) => frame.spaceKind == SpaceKind.infinite
      ? frame.tiles
      : [for (final page in frame.pages) ...page.tiles];

  _RetainedInk _looseInk(Mesh mesh, List<core.StyleRun>? styles) => switch (_loose[mesh]) {
    final kept? when listEquals(kept.styles, styles) => kept,
    _ => _loose[mesh] = _RetainedInk(mesh, styles),
  };

  _Live? _liveOf(FrameOut frame) {
    _Live? live(ui.Rect? page, bool dark, Mesh mesh, core.StyleRun? style, core.Transform? transform) =>
        transform == null || (mesh.indices.isEmpty && mesh.outlineCounts.isEmpty)
        ? null
        : (page: page, dark: dark, transform: transform, ink: _looseInk(mesh, style == null ? null : [style]));
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      return live(null, paper != null && isDarkPaper(paper.paperColor), frame.activeMesh, frame.activeStyle, frame.activeTransform);
    }
    for (final page in frame.pages) {
      if (page.activeTransform == null) continue;
      return live(_rectOf(page), isDarkPaper(page.paper.paperColor), page.activeMesh, page.activeStyle, page.activeTransform);
    }
    return null;
  }

  List<_Sheet> _sheetsOf(FrameOut frame, {List<core.VisibleTile>? added}) {
    _Inks inks(List<core.VisibleTile> tiles) => added == null
        ? [
            for (final tile in tiles)
              if (_pictures[tile.id] case final picture?) (tile.transform, picture),
          ]
        : [
            for (final piece in added)
              if (frame.spaceKind == SpaceKind.infinite || tiles.any((tile) => tile.id == piece.id))
                (piece.transform, _looseInk(piece.addedMesh!, piece.addedStyles)),
          ];
    final paper = frame.infinitePaper;
    return frame.spaceKind == SpaceKind.infinite
        ? [(page: null, dark: paper != null && isDarkPaper(paper.paperColor), inks: inks(frame.tiles))]
        : [
            for (final page in frame.pages)
              (page: _rectOf(page), dark: isDarkPaper(page.paper.paperColor), inks: inks(page.tiles)),
          ];
  }

  static ui.Rect? _ownBox(core.VisibleTile tile) {
    final core.VisibleTile(:bounds, transform: core.Transform(:scale, :translateX, :translateY)) = tile;
    if (bounds.length != 4 || bounds[2] <= bounds[0] || bounds[3] <= bounds[1]) return null;
    return ui.Rect.fromLTRB((bounds[0] - translateX) / scale, (bounds[1] - translateY) / scale,
        (bounds[2] - translateX) / scale, (bounds[3] - translateY) / scale);
  }

  static ui.Rect _placedBox((core.Transform, _RetainedInk) ink) {
    final (core.Transform(:scale, :translateX, :translateY), picture) = ink;
    final box = picture.box;
    return ui.Rect.fromLTRB(box.left * scale + translateX, box.top * scale + translateY,
        box.right * scale + translateX, box.bottom * scale + translateY);
  }

  static bool _livePast(_Live live) => live.page != null && !_within(_placedBox((live.transform, live.ink)), live.page!);

  void _keepToPage(ui.Canvas canvas, FrameOut frame, ui.Rect? page, void Function(ui.Canvas, bool faint) paint, {required bool past}) {
    if (page == null) return paint(canvas, false);
    if (past) {
      canvas.save();
      _clipOut(canvas, frame.pages);
      for (final card in _cardsPastEdges) {
        canvas.clipRect(card, clipOp: ui.ClipOp.difference, doAntiAlias: false);
      }
      _paintFaint(canvas, (canvas) => paint(canvas, true));
      canvas.restore();
    }
    canvas
      ..save()
      ..clipRect(page);
    paint(canvas, false);
    canvas.restore();
  }

  void _paintFaint(ui.Canvas canvas, void Function(ui.Canvas) paint) {
    debugFaintLayers++;
    canvas.saveLayer(viewport.isEmpty ? null : ui.Offset.zero & viewport, ui.Paint()..color = Colors.white.withValues(alpha: 0.32));
    paint(canvas);
    canvas.restore();
  }

  void _clipOut(ui.Canvas canvas, Iterable<PageFrameOut> pages) {
    for (final page in pages) {
      canvas.clipRect(_rectOf(page), clipOp: ui.ClipOp.difference);
    }
  }

  void _aroundRaisedLive(ui.Canvas canvas, Iterable<EmbedFrame> embeds, void Function() paint) {
    canvas.save();
    clipOutCards(canvas, _raisedLive(embeds), viewport);
    paint();
    canvas.restore();
  }

  List<ui.RRect> _raisedLive(Iterable<EmbedFrame> embeds) => [
    for (final embed in embeds)
      if (embed.inkFrom != null && livePages.contains(embed.id)) embed.card(viewport),
  ];

  List<ui.RRect> _liveCards(FrameOut frame) => [
    for (final page in frame.pages)
      for (final embed in page.pinnedEmbeds)
        if (livePages.contains(embed.id)) embed.card(viewport),
  ];

  void _paintCardsPastEdges(FrameOut frame, double ratio) {
    if (vello?.textureOutdated ?? false) return;
    final beyond = [
      for (final page in frame.pages)
        for (final embed in _embedsPast(page))
          if (!livePages.contains(embed.id)) embed.card(viewport),
    ];
    if (beyond.isEmpty) return;
    final live = _liveOf(frame);
    final past = [
      for (final (:page, dark: _, :inks) in _sheetsOf(frame))
        for (final ink in inks)
          if (_placedBox(ink) case final box when !_within(box, page!)) box,
      if (live != null && _livePast(live)) _placedBox((live.transform, live.ink)),
    ];
    final cards = _cardsPastEdges = [
      for (final card in beyond)
        if (card.outerRect case final box when past.any(box.overlaps))
          ui.Rect.fromLTRB((box.left * ratio).floor() / ratio, (box.top * ratio).floor() / ratio,
              (box.right * ratio).ceil() / ratio, (box.bottom * ratio).ceil() / ratio),
    ];
    if (cards.isEmpty) return;
    _between.add((canvas) {
      for (final card in cards) {
        canvas
          ..save()
          ..clipRect(card, doAntiAlias: false);
        _clipOut(canvas, frame.pages);
        clipOutCards(canvas, _liveCards(frame), viewport);
        _paintDesk(canvas, frame, onInk: (canvas, page, tiles, dark, {isDesk = false}) {
          _paintPart(canvas, card.intersect(ui.Offset.zero & viewport), [
            for (final tile in tiles)
              if (_pictures[tile.id] case final picture?) (tile.transform, picture),
            if (page.activeTransform case final transform?)
              (transform, _looseInk(page.activeMesh, page.activeStyle == null ? null : [page.activeStyle!])),
          ], dark, ratio);
        });
        canvas.restore();
      }
    });
  }

  void _paintPageEdges(ui.Canvas canvas, FrameOut frame) {
    canvas.save();
    clipOutCards(canvas, _liveCards(frame), viewport);
    for (final (i, page) in frame.pages.indexed) {
      canvas.save();
      _clipOut(canvas, frame.pages.skip(i));
      _paintShadows(canvas, page);
      canvas.restore();
      _paintPageEdge(canvas, page);
    }
    canvas.restore();
  }

  List<Glow> _glowOf(Iterable<(core.Transform, _RetainedInk)> inks, bool dark) => [
    for (final (transform, picture) in inks)
      if (picture.highlightersFor(overlap, dark) case final paths when paths.isNotEmpty) (transform, paths),
  ];

  _ShownGlow _glowOn(VelloTiles texture, FrameOut frame) {
    final dark = _isFloatingDarkPaper(frame);
    if (_lastGlow case final last?) {
      if (texture.draggedPose case final pose?) return (floating: last.floating, pose: pose, stretch: last.stretch);
    }
    final selection = frame.selection;
    if (!texture.showsFloating || selection == null || selection.pivot.length != 2 || selection.moved.length != 2) {
      return (floating: const [], pose: _still, stretch: (1, 1));
    }
    return (
      floating: _glowOf(_floatingInks, dark),
      pose: _floatingOf(selection, const []).pose,
      stretch: (selection.stretch?.x ?? 1, selection.stretch?.y ?? 1),
    );
  }

  bool _paintUnderTexture(ui.Canvas canvas, FrameOut frame, double ratio) {
    final texture = vello!;
    final kept = texture.keptByTexture;
    _shownGlow = _glowOn(texture, frame);
    canvas.save();
    final patch = _patch;
    if (kept != null) canvas.clipRect(kept, doAntiAlias: false);
    if (patch != null) canvas.clipRect(patch, clipOp: ui.ClipOp.difference, doAntiAlias: false);
    if (texture.pictureMoved case final moved?) canvas.transform(moved.storage);
    for (final (page, glow) in texture.glow) {
      if (glow.isEmpty) continue;
      canvas.save();
      if (page != null) canvas.clipRect(page);
      paintGlow(canvas, glow);
      canvas.restore();
    }
    canvas.restore();
    if (patch != null) {
      final key = (patch, frame.mark, frame.viewRevision, viewport, ratio, overlap);
      if (_patchKey != key) {
        _dropPatch();
        final recorder = ui.PictureRecorder();
        final part = ui.Canvas(recorder)..clipRect(patch, doAntiAlias: false);
        _paintSheets(part, frame, patch, _sheetsOf(frame), ratio);
        _patchPicture = recorder.endRecording();
        _patchKey = key;
      }
      canvas.drawPicture(_patchPicture!);
    }
    if (kept == null) {
      _edges.clear();
      return patch != null;
    }
    final dark = _darkPages(frame);
    if (dark.entries.any((page) => _edgesDark[page.key] == !page.value)) _edges.clear();
    _edgesDark = dark;
    List<_Sheet>? sheets;
    final rendered = _edges.paint(
      canvas,
      mark: frame.mark,
      kept: kept,
      viewport: viewport,
      ratio: ratio,
      look: (viewport, ratio, overlap),
      draw: (canvas, part, nudge) => _paintSheets(canvas, frame, part, sheets ??= _nudged(_sheetsOf(frame), nudge), ratio),
    );
    if (_missesInk(frame)) _edges.clear();
    return rendered || patch != null;
  }

  static Map<BigInt, bool> _darkPages(FrameOut frame) => {
    if (frame.infinitePaper case final paper?) BigInt.zero: isDarkPaper(paper.paperColor),
    for (final page in frame.pages) page.pageId: isDarkPaper(page.paper.paperColor),
  };

  bool _missesInk(FrameOut frame) =>
      frame.tiles.any((tile) => !_pictures.containsKey(tile.id)) ||
      frame.pages.any((page) => page.tiles.any((tile) => !_pictures.containsKey(tile.id)));

  static List<_Sheet> _nudged(List<_Sheet> sheets, ui.Offset by) => by == ui.Offset.zero
      ? sheets
      : [
          for (final (:page, :dark, :inks) in sheets)
            (
              page: page?.shift(by),
              dark: dark,
              inks: [
                for (final (t, ink) in inks)
                  (core.Transform(scale: t.scale, translateX: t.translateX + by.dx, translateY: t.translateY + by.dy), ink),
              ],
            ),
        ];

  bool _paintSheets(ui.Canvas canvas, FrameOut frame, ui.Rect part, List<_Sheet> sheets, double ratio) {
    var rendered = false;
    for (final (:page, :dark, :inks) in sheets) {
      final past = page == null ? const <(core.Transform, _RetainedInk)>[] : [
        for (final ink in inks)
          if (_placedBox(ink) case final box when !_within(box, page) && box.overlaps(part)) ink,
      ];
      if (past.isEmpty && (inks.isEmpty || page != null && !page.overlaps(part))) continue;
      final near = [for (final ink in inks) if (_placedBox(ink).overlaps(part.inflate(2 / ratio))) ink];
      _keepToPage(canvas, frame, page, past: past.isNotEmpty, (canvas, faint) {
        rendered |= _paintPart(canvas, part, faint ? past : near, dark, ratio);
      });
    }
    return rendered;
  }

  void _paintAdded(ui.Canvas canvas, FrameOut frame, double ratio) {
    final added = vello!.addedInk;
    if (added.isEmpty) return;
    canvas.save();
    if (_patch case final patch?) canvas.clipRect(patch, clipOp: ui.ClipOp.difference, doAntiAlias: false);
    _paintSheets(canvas, frame, vello!.keptByTexture ?? ui.Offset.zero & viewport, _sheetsOf(frame, added: added), ratio);
    canvas.restore();
  }

  bool _paintPart(ui.Canvas canvas, ui.Rect part, List<(core.Transform, _RetainedInk)> inks, bool dark, double ratio) {
    final region = ui.Rect.fromLTRB(
      (part.left * ratio).roundToDouble(),
      (part.top * ratio).roundToDouble(),
      (part.right * ratio).roundToDouble(),
      (part.bottom * ratio).roundToDouble(),
    );
    final ink = ScreenInk(viewport, ratio, maxPixels: 1 << 26, maxRuns: 1 << 22, region: region);
    final recorder = ui.PictureRecorder();
    final strip = ui.Canvas(recorder);
    try {
      for (final (t, picture) in inks) {
        if (!_placedBox((t, picture)).inflate(1).overlaps(part)) continue;
        if (picture.inkFor(overlap, dark) case final content?) ink.add(strip, content, _placed(t, _still));
      }
      ink.flush(strip);
      canvas.drawPicture(recorder.endRecording());
      return ink.rendered;
    } on ScreenInkBudgetExceeded {
      recorder.endRecording().dispose();
      canvas
        ..save()
        ..clipRect(part, doAntiAlias: false);
      _paintRough(canvas, _roughInk(ratio, part), inks, dark);
      canvas.restore();
      return true;
    }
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
      paintSelectionOutline(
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

  void _paintPages(ui.Canvas canvas, FrameOut frame, {required _OnInk? onInk, ui.Canvas? over}) {
    _paintDesk(canvas, frame, onInk: onInk, over: over);
    for (final page in frame.pages) {
      final rect = _rectOf(page);
      if (rect.isEmpty) continue;
      if (onInk != null) _paintShadows(canvas, page);
      canvas.save();
      canvas.clipRect(rect);
      _paintPagePaper(canvas, page);
      _paintEmbeds(canvas, _baseEmbeds(page.pinnedEmbeds));
      final dark = isDarkPaper(page.paper.paperColor);
      if (over == null || over == canvas) {
        onInk?.call(canvas, page, page.tiles, dark);
      } else if (onInk != null) {
        over
          ..save()
          ..clipRect(rect);
        onInk(over, page, page.tiles, dark);
        over.restore();
      }
      canvas.restore();
      if (onInk != null) _paintPageEdge(canvas, page);
    }
  }

  void _paintDesk(ui.Canvas canvas, FrameOut frame, {required _OnInk? onInk, ui.Canvas? over}) {
    if (!viewport.isEmpty) canvas.drawRect(ui.Offset.zero & viewport, ui.Paint()..color = deskColor);
    for (final page in frame.pages) {
      final rect = _rectOf(page);
      final embeds = _embedsPast(page);
      final raisedPast = onInk == null ? const <EmbedFrame>[] : _raisedPast(page);
      final tiles = [
        if (onInk != null && page.hasOverflow)
          for (final tile in page.tiles)
            if (_pictures[tile.id] case final picture when picture == null || !_within(_placedBox((tile.transform, picture)), rect)) tile,
      ];
      final live = onInk != null &&
          page.activeTransform != null &&
          !_within(_placedBox((page.activeTransform!, _looseInk(page.activeMesh, page.activeStyle == null ? null : [page.activeStyle!]))), rect);
      if (embeds.isEmpty && raisedPast.isEmpty && tiles.isEmpty && !live) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      _paintFaint(canvas, (canvas) {
        if (embeds.isNotEmpty) _paintEmbeds(canvas, _baseEmbeds(page.pinnedEmbeds), shadows: false);
        onInk?.call(canvas, page, tiles, dark, isDesk: true);
      });
      if (onInk == null || over == null || over == canvas) continue;
      for (final embed in embeds.where((embed) => livePages.contains(embed.id))) {
        over
          ..save()
          ..clipRRect(embed.card(viewport))
          ..clipRect(rect, clipOp: ui.ClipOp.difference);
        _paintFaint(over, (over) => onInk(over, page, tiles, dark, isDesk: true));
        over.restore();
      }
    }
  }

  void _paintPagePaper(ui.Canvas canvas, PageFrameOut page) => paintPagePaper(
    canvas,
    _rectOf(page),
    page.paper,
    pageWidthMm: pageWidthMm,
    pageHeightMm: pageHeightMm,
    backgroundImage: page.paper.imageAssetId != null ? assets[page.paper.imageAssetId!] : null,
    cullRect: viewport.isEmpty ? null : ui.Offset.zero & viewport,
  );

  void Function(ui.Canvas canvas)? _infinitePaperOf(FrameOut frame) => switch (frame.infinitePaper) {
    final paper? => (canvas) => paintInfinitePaper(canvas, viewport, paper, frame.infinitePattern),
    null => null,
  };

  bool _isPatched(EmbedFrame embed) => embed.inkFrom != null && !livePages.contains(embed.id);

  List<EmbedFrame> _baseEmbeds(List<EmbedFrame> embeds) =>
      RaisedCards.hasRaisedIn(embeds) ? [for (final embed in embeds) if (!_isPatched(embed)) embed] : embeds;

  List<EmbedFrame> _embedsPast(PageFrameOut page) => [
    if (page.hasOverflow)
      for (final embed in page.pinnedEmbeds)
        if (!_isPatched(embed) && !_within(embed.card(viewport).outerRect, _rectOf(page))) embed,
  ];

  List<EmbedFrame> _raisedPast(PageFrameOut page) => [
    if (page.hasOverflow)
      for (final embed in page.pinnedEmbeds)
        if (embed.inkFrom != null && !_within(embed.card(viewport).outerRect, _rectOf(page))) embed,
  ];

  CustomPainter? barInk(EmbedFrame embed, ui.Rect bar) {
    final frame = screenFrame;
    if (frame == null || !bar.overlaps(ui.Offset.zero & viewport)) return null;
    final page = frame.pages.where((page) => page.pinnedEmbeds.contains(embed)).firstOrNull;
    final tiles = page?.tiles ?? frame.tiles;
    final from = embed.barInkFrom ?? embed.inkFrom ?? 0;
    final rect = page == null ? null : _rectOf(page);
    final live = _liveOf(frame);
    final wet = live != null && live.page == rect && _placedBox((live.transform, live.ink)).overlaps(bar);
    if (!wet && from >= tiles.length) return null;
    final paper = page?.paper ?? frame.infinitePaper;
    final dark = paper != null && isDarkPaper(paper.paperColor);
    RaisedTileInk? inkOf(BigInt id) {
      final ink = id == VelloTiles.liveId ? live?.ink : _pictures[id];
      return ink == null ? null : (token: ink, box: ink.box, inkFor: ink.inkFor);
    }

    List<core.VisibleTile>? crossing;
    void include(core.VisibleTile tile) {
      if (RaisedCards.tileTouchesBoxes(tile, bar, [bar], dark, overlap, inkOf)) (crossing ??= []).add(tile);
    }
    for (var i = from; i < tiles.length; i++) {
      final tile = tiles[i];
      final bounds = tile.bounds;
      if (bounds.length == 4 && (bounds[2] < bar.left || bounds[0] > bar.right || bounds[3] < bar.top || bounds[1] > bar.bottom)) continue;
      include(tile);
    }
    if (wet) include(core.VisibleTile(id: VelloTiles.liveId, transform: live.transform, bounds: _noBounds));
    final shown = crossing;
    if (shown == null) return null;
    return _BarInk(bar, (canvas) {
      void draw(ui.Canvas canvas, bool faint) {
        RaisedCards.paintLaterInk(canvas, shown, itemBounds: bar, cardBoxes: [bar], recordedArea: bar,
            darkPaper: dark, overlap: overlap, inkOf: inkOf);
      }
      _keepToPage(canvas, frame, rect, draw, past: rect != null && !_within(bar, rect));
    });
  }

  RaisedTileInk? _raisedInkOf(BigInt id) {
    final retained = _pictureShows.containsKey(id) ? _pictureShows[id] : _pictures[id];
    if (retained == null) return null;
    return (token: retained, box: retained.box, inkFor: retained.inkFor);
  }

  void _paintRaisedSheet(
    ui.Canvas canvas,
    int pageId,
    List<EmbedFrame> embeds,
    List<core.VisibleTile> tiles,
    bool dark, {
    required bool shadows,
    required bool countGroups,
    ui.Rect? clipTo,
    void Function(ui.Canvas canvas)? paintPaper,
  }) => _raised.paintSheet(
    canvas,
    pageId: pageId,
    embeds: embeds,
    tiles: tiles,
    livePages: livePages,
    viewport: viewport,
    darkPaper: dark,
    overlap: overlap,
    roundEmbeds: roundEmbeds,
    shadows: shadows,
    countGroups: countGroups,
    clipTo: clipTo,
    pixelRatio: pixelRatio,
    paintPaper: paintPaper,
    inkOf: _raisedInkOf,
    paintCard: _paintCard,
    paintTexts: (canvas, frames) => _paintTexts(canvas, [for (final frame in frames) if (frame.id != texts.typed) frame]),
  );

  void _queueRaisedBetween(FrameOut frame) {
    if (!RaisedCards.hasRaised(frame)) return;
    _raisedDeferred = true;
    if (frame.spaceKind == SpaceKind.infinite) {
      final paper = frame.infinitePaper;
      final dark = paper != null && isDarkPaper(paper.paperColor);
      _between.add((canvas) => _paintRaisedSheet(canvas, 0, frame.pinnedEmbeds, frame.tiles, dark, shadows: true, countGroups: true, paintPaper: _infinitePaperOf(frame)));
      return;
    }
    for (final page in frame.pages) {
      if (!RaisedCards.hasRaisedIn(page.pinnedEmbeds)) continue;
      final rect = _rectOf(page);
      if (rect.isEmpty) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      final past = _raisedPast(page);
      _between.add((canvas) {
        if (past.isNotEmpty) {
          canvas.save();
          _clipOut(canvas, frame.pages);
          _paintFaint(canvas, (c) => _paintRaisedSheet(c, -(page.pageId.toInt() + 1), past, page.tiles, dark, shadows: false, countGroups: false));
          canvas.restore();
        }
        canvas
          ..save()
          ..clipRect(rect);
        _paintRaisedSheet(canvas, page.pageId.toInt() + 1, page.pinnedEmbeds, page.tiles, dark, shadows: true, countGroups: true, clipTo: rect, paintPaper: (canvas) => _paintPagePaper(canvas, page));
        canvas.restore();
      });
    }
  }

  void _paintShadows(ui.Canvas canvas, PageFrameOut page) {
    final rect = _rectOf(page);
    canvas
      ..drawRect(rect.translate(0, 2.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.07))
      ..drawRect(rect.translate(0, 1.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.05));
    if (!roundEmbeds) return;
    for (final embed in page.pinnedEmbeds.where((embed) => !embed.text && !_isPatched(embed))) {
      paintCardShadow(canvas, embed.card(viewport), viewport);
    }
  }

  static void _paintPageEdge(ui.Canvas canvas, PageFrameOut page) => canvas.drawRect(
    _rectOf(page),
    ui.Paint()
      ..color = pageEdgeColor(darkPaper: isDarkPaper(page.paper.paperColor))
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.0,
  );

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
    for (final image in _damagedImages.values) {
      image.dispose();
    }
    _damagedImages.clear();
    for (final image in _textImages.values) {
      image.dispose();
    }
    _textImages.clear();
    texts.relieve();
    _raised.clear();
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

  void _paintCard(ui.Canvas canvas, EmbedFrame frame, {required bool shadows}) {
    if (frame.text) {
      _paintTexts(canvas, [if (frame.id != texts.typed) frame]);
      return;
    }
    final rect = frame.pictureRect;
    final card = frame.card(viewport);
    if (roundEmbeds && shadows) paintCardShadow(canvas, card, viewport);
    canvas.save();
    if (roundEmbeds) canvas.clipRRect(card);
    if (frame.fullLength) {
      embeds.paintColumn?.call(canvas, frame.id, rect, viewport, pixelRatio);
    } else if (canvas is VelloCanvas && canvas.completeFrame && (frame.damaged || embeds.failed(frame.picture))) {
      _paintSceneDamaged(canvas, rect, frame.picture);
    } else {
      embeds.paint(canvas, rect, frame.picture, damaged: frame.damaged, pixelRatio: pixelRatio);
    }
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
      _paintCard(canvas, frame, shadows: shadows);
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

  void paintSelectionOutline(ui.Canvas canvas, Float32List outline) {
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
    _dropPatch();
    _raised.dispose();
    _edges.clear();
    vello?.dispose();
    composer?.dispose();
    _outlineImage?.image.dispose();
    _outlineImage = null;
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

class _BarInk extends CustomPainter {
  _BarInk(this.bar, this.draw);

  final ui.Rect bar;
  final void Function(ui.Canvas) draw;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    canvas
      ..save()
      ..clipRect(ui.Offset.zero & size, doAntiAlias: false)
      ..translate(-bar.left, -bar.top);
    draw(canvas);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BarInk oldDelegate) => true;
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
  bool shouldRepaint(CanvasPainter oldDelegate) => recording == null || oldDelegate.recording != recording;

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
  _RetainedInk(this.mesh, this.styles, {ui.Rect? box}) : _knownBox = box;

  final Mesh mesh;
  final List<core.StyleRun>? styles;
  final ui.Rect? _knownBox;
  late final box = _knownBox ?? _boxOf(mesh);
  ({HighlighterOverlap overlap, bool darkPaper, VelloInk? ink})? _converted;
  (VelloInk, List<(ui.Path, ui.Paint)>)? _highlighters;

  static ui.Rect _boxOf(Mesh mesh) {
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (final points in [mesh.vertices, mesh.outlinePoints]) {
      for (var i = 0; i + 1 < points.length; i += 2) {
        left = math.min(left, points[i]);
        top = math.min(top, points[i + 1]);
        right = math.max(right, points[i]);
        bottom = math.max(bottom, points[i + 1]);
      }
    }
    return left > right ? ui.Rect.zero : ui.Rect.fromLTRB(left, top, right, bottom);
  }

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
