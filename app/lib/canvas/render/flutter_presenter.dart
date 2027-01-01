import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors, IconData, Icons;
import 'package:flutter/rendering.dart';

import 'drag_backdrop.dart';
import 'edge_slices.dart';
import 'embed_images.dart';
import 'frame_presenter.dart';
import 'frame_owner.dart' show FrameReason;
import 'live_run_bands.dart';
import 'paper_cache.dart';
import 'paper_painter.dart';
import 'picture_memory.dart';
import 'vello_compose.dart';
import 'vello_screen_ink.dart';
import 'vello_screen_upload.dart';
import 'vello_tiles.dart';
import 'vello_texture.dart' show DirectVelloTiles;
import 'pinned_card.dart';
import 'recorder_rest.dart';
import 'raised_cards.dart';
import 'retained_ink.dart';
import 'text_boxes.dart';
import 'typed_page_layout.dart' show typedPageFarThreshold;
import '../../settings.dart';
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../theme/brand.dart';

export 'highlighter.dart' show highlighterInk, highlighterStrength;
export 'vello_tiles.dart' show Glow;
export 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;

typedef _OnInk = void Function(ui.Canvas canvas, PageFrameOut page, List<core.VisibleTile> tiles, bool dark, {bool isDesk});

typedef _ShownGlow = ({List<Glow> floating, InkPose pose, (double, double) stretch});

enum _FramePath {
  ready, sync, upload;

  static _FramePath choose(RetainedInk ink, List<core.VisibleTile> tiles, LiveInk? live, double ratio, bool aligned,
      {required bool infinite, required bool covers, required bool floating, required bool raised,
      required bool hasComposer, required bool livePages}) {
    final cache = ink.vello;
    final moving = cache?.moving ?? false;
    bool cached(core.VisibleTile tile) => ink[tile.id] != null && cache?.canPaint(tile, ratio, interim: moving) == true;
    if ((infinite || covers || floating || live == null && (!hasComposer || livePages)) &&
        (!floating || cache?.canPaintFloating == true) && (aligned || cache?.directEligible != true) &&
        tiles.every(cached) && (live == null || cache?.canPaint(live.tile, ratio) == true)) {
      return ready;
    }
    return infinite || covers || livePages || raised ? sync : upload;
  }
}

typedef _CommittedTile = (BigInt, BigInt?, core.Transform, TileInk);
typedef _CommittedView = ({
  (int, int)? batch,
  InkMark? mark,
  BigInt? epoch,
  bool floating,
  ui.Size viewport,
  double ratio,
  bool dark,
  HighlighterOverlap overlap,
});

class _CpuInkWork {
  final _timer = Stopwatch();
  int attempts = 0;
  int attemptedUs = 0;
  int accepted = 0;
  int acceptedUs = 0;

  void start() {
    attempts++;
    _timer
      ..reset()
      ..start();
  }

  void stop() {
    _timer.stop();
    attemptedUs += _timer.elapsedMicroseconds;
  }

  void accept() {
    accepted++;
    acceptedUs += _timer.elapsedMicroseconds;
  }
}

typedef _BackdropPaint = ({ScreenBackdrop? backdrop, _CpuInkWork? work});

class _SelectionBackdrop implements PictureHolder {
  _SelectionBackdrop(this.upload);

  final ScreenUpload upload;
  ScreenBackdrop? _picture;
  _CommittedView? _view;
  List<_CommittedTile> _tiles = const [];
  late InkCost _cost;

  @override
  int get bytes {
    final cached = _picture;
    if (cached == null) return 0;
    return _tiles.length * 64 + (upload.holdsBackdrop(cached.picture) ? 0 : cached.bytes);
  }

  @override
  void letGo(Kept rank, int bytes) => clear();

  void clear() {
    _picture?.picture.dispose();
    _picture = null;
    _tiles = const [];
    _view = null;
  }

  void validate(FrameOut frame, RetainedInk retained) {
    final view = _view;
    if (view == null) return;
    final (start, end) = view.batch ?? (0, frame.tiles.length);
    if (view.floating != retained.hasFloating || view.mark != frame.mark ||
        view.epoch != frame.presentationEpoch || end > frame.tiles.length || _tiles.length != end - start ||
        view.dark != selectionDark(frame) || view.overlap != retained.overlap) {
      clear();
      return;
    }
    for (var i = start; i < end; i++) {
      final tile = frame.tiles[i];
      final (id, generation, transform, ink) = _tiles[i - start];
      if (tile.id != id || tile.contentGeneration != generation || tile.transform != transform ||
          !identical(retained[id], ink)) {
        clear();
        return;
      }
    }
  }

  _BackdropPaint paint(ui.Canvas canvas, FrameOut frame, RetainedInk retained, ScreenInk ink,
      PictureMemory memory, void Function(ui.Canvas) draw, {(int, int)? batch}) {
    validate(frame, retained);
    final view = (
      batch: batch,
      mark: frame.mark,
      epoch: frame.presentationEpoch,
      floating: retained.hasFloating,
      viewport: ink.viewport,
      ratio: ink.ratio,
      dark: selectionDark(frame),
      overlap: retained.overlap,
    );
    if (_view == view && _picture != null) {
      final work = batch == null ? null : submission;
      work?.start();
      try {
        ink.chargeReplay(_cost);
        canvas.drawPicture(_picture!.picture);
      } finally {
        work?.stop();
      }
      return (backdrop: _picture, work: work);
    }
    clear();
    final tiles = <_CommittedTile>[];
    final (start, end) = batch ?? (0, frame.tiles.length);
    for (var i = start; i < end; i++) {
      final tile = frame.tiles[i];
      final content = retained[tile.id];
      if (content == null) {
        draw(canvas);
        return (backdrop: null, work: null);
      }
      tiles.add((tile.id, tile.contentGeneration, tile.transform, content));
    }
    final before = ink.usage;
    final vertices = ink.vertexBytes;
    final work = batch == null ? null : recording;
    work?.start();
    final recorder = ui.PictureRecorder();
    final ui.Picture picture;
    try {
      draw(ui.Canvas(recorder));
      picture = recorder.endRecording();
    } catch (_) {
      if (recorder.isRecording) recorder.endRecording().dispose();
      rethrow;
    } finally {
      work?.stop();
    }
    canvas.drawPicture(picture);
    final nested = (picture: picture, bytes: picture.approximateBytesUsed + ink.vertexBytes - vertices);
    _cost = (pixels: ink.usage.pixels - before.pixels, runs: ink.usage.runs - before.runs);
    if (_cost.runs == 0 || !memory.room(nested.bytes + tiles.length * 64, Kept.spare)) {
      picture.dispose();
      return (backdrop: _cost.runs == 0 ? null : nested, work: null);
    }
    _picture = nested;
    _tiles = tiles;
    _view = view;
    return (backdrop: nested, work: work);
  }

  late final recording = _CpuInkWork();
  late final submission = _CpuInkWork();
}

class FlutterPresenter implements FramePresenter, ScreenFramePresenter, ScreenStyle, LayeredPresenter, InkPathReporter {
  FlutterPresenter({
    bool reuseLiveBands = const bool.fromEnvironment('CANVELIS_LIVE_RUN_BANDS'),
    EmbedImages? embeds,
    VelloTiles? vello,
    this.packCommittedAxis = const bool.fromEnvironment('CANVELIS_PACK_COMMITTED_AXIS', defaultValue: true),
    this.packAxisSelection = const bool.fromEnvironment('CANVELIS_PACK_AXIS_SELECTION'),
    this.packSelection = const bool.fromEnvironment('CANVELIS_PACK_SELECTION'),
    this.reuseCpuInk = const bool.fromEnvironment('CANVELIS_CPU_INK_REUSE'),
    this.composer,
    void Function(List<RetainedTileAck>)? onRetainedAcks,
    ScreenUpload? screenUpload,
  }) : _ink = RetainedInk(vello, onRetainedAcks),
       _ownsEmbeds = embeds == null,
       embeds = embeds ?? EmbedImages((id) => imageAssetBytes(assetId: id), memory: composer?.memory ?? vello?.memory) {
    this.screenUpload = screenUpload ?? ScreenUpload(const BridgeCompositor(preferGpu: false), memory: this.embeds.memory);
    this.embeds.addListener(_dropScreen);
    _liveBands = reuseLiveBands ? LiveRunBands(this.embeds.memory) : null;
    _paperCache = PaperCache(this.embeds.memory);
    this.embeds.memory.join(_backdrop);
    this.embeds.memory.join(_floatingRuns);
  }

  final RetainedInk _ink;
  late final PaperCache _paperCache;
  late final LiveRunBands? _liveBands;
  int get liveBandBytes => _liveBands?.bytes ?? 0;
  int get reusedLiveRuns => _liveBands?.reused ?? 0;
  final bool packSelection;
  final bool packAxisSelection;
  final bool packCommittedAxis;
  int _committedAxisBatches = 0;
  int get committedAxisBatches => _committedAxisBatches;
  bool get _packFloating => packSelection || packAxisSelection;
  int _axisSelections = 0;
  int get axisSelections => _axisSelections;
  final bool reuseCpuInk;

  ({
    int recordAttempts, int recordAttemptUs, int recordings, int recordUs,
    int replayAttempts, int submitAttemptUs, int replays, int submitUs,
  }) get cpuInkStats => (
    recordAttempts: _backdrop.recording.attempts,
    recordAttemptUs: _backdrop.recording.attemptedUs,
    recordings: _backdrop.recording.accepted,
    recordUs: _backdrop.recording.acceptedUs,
    replayAttempts: _backdrop.submission.attempts,
    submitAttemptUs: _backdrop.submission.attemptedUs,
    replays: _backdrop.submission.accepted,
    submitUs: _backdrop.submission.acceptedUs,
  );

  late final _dragBackdrop = DragBackdrop(embeds.memory);
  late final _backdrop = _SelectionBackdrop(screenUpload);
  late final _floatingRuns = FloatingRuns(embeds.memory);

  void _clearSelectionInk() {
    _backdrop.clear();
    _floatingRuns.clear();
  }

  VelloTiles? get vello => _ink.vello;
  final VelloComposer? composer;
  late final ScreenUpload screenUpload;
  final EmbedImages embeds;
  final bool _ownsEmbeds;
  FrameOut? _frame;
  ReplayCards? _replayCards;
  late final texts = TextBoxes(memory: embeds.memory, round: roundEmbeds, visible: () => _frame?.pinned);
  @override
  double pixelRatio = 1;
  bool _disposed = false;
  bool _exporting = false;

  final _above = <void Function(ui.Canvas)>[];
  final _between = <void Function(ui.Canvas)>[];
  final _raisedDesk = <BigInt, ({ui.Picture picture, List<ui.Rect> repairs})>{};
  final _raised = RaisedCards();
  bool _raisedDeferred = false;
  Map<BigInt, TileInk?> _shownInk = const {};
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
    final target = pinned[at];
    final card = target.pdf
        ? ui.RRect.fromRectAndRadius(pinnedOnPixels(target.pictureRect, pixelRatio), target.card.tlRadius)
        : target.card;
    canvas.clipRRect(card);
    var above = pinned.skip(at + 1);
    if (screenFrame case final frame? when target.pdf && frame.pages.isNotEmpty) {
      final owner = frame.pages.where((sheet) => sheet.pinnedEmbeds.any((item) => item.id == page)).firstOrNull;
      if (owner == null) return;
      canvas.clipRect(pageRect(owner));
      final ids = {for (final item in owner.pinnedEmbeds) item.id};
      above = above.where((embed) => ids.contains(embed.id));
    }
    final reach = card.outerRect.inflate(target.pdf && roundEmbeds ? cardShadowReach : 0);
    _paintEmbeds(canvas, [
      for (final embed in above)
        if ((embed.inkFrom == null || target.pdf && livePages.contains(embed.id)) && embed.card.outerRect.overlaps(reach)) embed,
    ], overPdf: target.pdf ? card.outerRect : null);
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

  ({String outline, double ratio, ui.Size viewport, ui.Rect rect, ui.Image image})? _outlineImage;
  final _damagedImages = <(double, double, double, bool, ui.Color, ui.Color), ui.Image>{};
  @visibleForTesting
  int get debugMeshUpdates => _ink.meshUpdates;

  @visibleForTesting
  int debugFaintLayers = 0;

  @visibleForTesting
  int get debugLiftedReused => _ink.liftedReused;

  @visibleForTesting
  int get debugClonedReused => _ink.clonedReused;

  @visibleForTesting
  int get debugLastChangedMeshTiles => _ink.lastChangedMeshTiles;

  @visibleForTesting
  bool get debugLastSelectionDropped => _ink.lastSelectionDropped;

  @visibleForTesting
  int get debugGenerationCount => _ink.generationCount;

  @visibleForTesting
  int get debugInkTileCount => _ink.count;

  @visibleForTesting
  int get raisedGroups => _raised.lastGroups;

  @visibleForTesting
  int get raisedRecordings => _raised.recordings;

  bool roundEmbeds = true;

  InkPresentationPath _lastInkPath = InkPresentationPath.unknown;
  CompositionPresentationPath _lastCompositionPath = CompositionPresentationPath.unknown;

  InkPresentationPath get lastInkPath => _lastInkPath;

  @override
  String get lastInkPathName => _lastInkPath.name;

  CompositionPresentationPath get lastCompositionPath => _lastCompositionPath;

  HighlighterOverlap get overlap => _ink.overlap;
  @override
  set overlap(HighlighterOverlap value) => _ink.overlap = value;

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
  ui.Color selectionInk = selectionColor;
  @override
  ui.Color pageInk = BrandTokens.light.ink;
  @override
  ui.Color pagePaper = Colors.white;
  @override
  ui.Color pageSheet = Colors.white;
  @override
  ui.Color pageLine = BrandTokens.light.line;
  @override
  ui.Color pageSubtleInk = BrandTokens.light.graphite;

  @override
  double pageWidthMm = 210.0;
  @override
  double pageHeightMm = 297.0;

  @override
  Map<int, ui.Image> assets = const {};

  bool _tileReady(core.VisibleTile tile, double ratio, {required bool interim}) {
    final cache = vello;
    return cache != null && !cache.coversCommittedWithTexture && cache.canPaint(tile, ratio, interim: interim);
  }

  void _drawCommittedBatch(ui.Canvas canvas, ScreenInk ink, List<(VelloInk, InkPlacement)> pieces) {
    if (pieces.isEmpty) return;
    if (ink.tryDrawAxisSelection(canvas, pieces)) {
      ink.committedAxisBatches++;
    } else {
      for (final (content, placement) in pieces) {
        ink.add(canvas, content, placement);
      }
      ink.flush(canvas);
    }
    pieces.clear();
  }

  Set<core.VisibleTile>? _livePageHits(List<core.VisibleTile> tiles, ScreenInk ink, bool dark, LiveInk? tail, bool aligned) {
    final ratio = ink.ratio;
    final remaining = ink.maxPixels - ink.usage.pixels;
    if (!viewport.isFinite || !ratio.isFinite || ratio <= 0) return null;
    final viewPixels = (viewport.width * ratio).ceil() * (viewport.height * ratio).ceil();
    final measure = viewPixels > remaining;
    final view = ui.Rect.fromLTWH(0, 0, viewport.width * ratio, viewport.height * ratio);
    int pixels(ui.Rect bounds) {
      final box = ui.Rect.fromLTRB(bounds.left * ratio, bounds.top * ratio, bounds.right * ratio, bounds.bottom * ratio)
          .inflate(1).intersect(view);
      if (box.isEmpty) return 0;
      return (box.right.ceil() - box.left.floor()) * (box.bottom.ceil() - box.top.floor());
    }

    final hits = Set<core.VisibleTile>.identity();
    var total = 0;
    ui.Rect? run;
    for (final tile in tiles) {
      final picture = _ink[tile.id];
      if (_tileReady(tile, ratio, interim: false)) {
        hits.add(tile);
        if (run != null) total += pixels(run);
        run = null;
      } else if (picture != null) {
        final box = _placedBox((tile.transform, picture));
        if (!box.isFinite) return null;
        final first = run == null;
        run = run?.expandToInclude(box) ?? box;
        if (first && total > 0 && total + pixels(run) > remaining) break;
      }
    }
    ui.Rect? combined;
    var contours = 0;
    if (tail != null && total + viewPixels > remaining && (!aligned || !vello!.canPaint(tail.tile, ratio))) {
      final content = tail.ink.inkFor(overlap, tail.dark);
      if (content != null && content.layers.every((layer) => layer.blend == ui.BlendMode.srcOver)) {
        final box = _placedBox((tail.tile.transform, tail.ink));
        if (!box.isFinite || tail.tile.transform.scale <= 0) return null;
        run = run?.expandToInclude(box) ?? box;
        combined = box;
        contours = content.counts.length;
      }
    }
    if (total + (run == null ? 0 : pixels(run)) <= remaining) return hits;
    for (final tile in tiles) {
      final content = _ink[tile.id]?.inkFor(overlap, dark);
      if (content == null || content.layers.any((layer) => layer.blend != ui.BlendMode.srcOver)) return null;
      if (!measure) continue;
      contours += content.counts.length;
      final transform = tile.transform;
      if (contours > 1 << 18 || transform.scale <= 0) return null;
      final bounds = content.layerBounds;
      for (var i = 0; i < bounds.length; i += 4) {
        final box = ui.Rect.fromLTRB(
          bounds[i] * transform.scale + transform.translateX,
          bounds[i + 1] * transform.scale + transform.translateY,
          bounds[i + 2] * transform.scale + transform.translateX,
          bounds[i + 3] * transform.scale + transform.translateY,
        );
        if (!box.isFinite) return null;
        combined = combined?.expandToInclude(box) ?? box;
      }
    }
    if (measure && (combined == null || pixels(combined) > remaining)) return null;
    return hits..clear();
  }

  void _paintTiles(ui.Canvas canvas, List<core.VisibleTile> tiles, bool dark, double ratio,
      {ScreenInk? ink, bool rough = false, bool pack = false, bool livePage = false, LiveInk? tail, bool aligned = true}) {
    final cache = vello;
    final interim = rough || cache?.moving == true;
    final hits = livePage && !interim && cache != null && ink != null && tiles.length >= 3
        ? _livePageHits(tiles, ink, dark, tail, aligned)
        : null;
    final pending = pack ? <(VelloInk, InkPlacement)>[] : null;
    for (final tile in tiles) {
      if (canvas is! VelloCanvas && cache != null &&
          (ink == null || (hits?.contains(tile) ?? _tileReady(tile, ratio, interim: interim)))) {
        if (pending != null) _drawCommittedBatch(canvas, ink!, pending);
        ink?.flush(canvas);
        _withTransform(canvas, tile.transform, () => cache.paint(canvas, tile, ratio, interim: interim));
        continue;
      }
      final picture = _ink[tile.id];
      final content = picture?.inkFor(overlap, dark);
      if (canvas is VelloCanvas) {
        if (picture == null) {
          if (tile.contentGeneration != null) canvas.refused ??= 'missing retained ink';
        } else if (content == null) {
          canvas.refused ??= 'ink Vello cannot draw';
          return;
        } else {
          _withTransform(canvas, tile.transform, () => canvas.drawInk(content));
        }
      } else if (content != null) {
        final placement = _placed(tile.transform, _still);
        if (pending != null) {
          pending.add((content, placement));
        } else {
          ink!.add(canvas, content, placement, marks: rough ? picture!.highlightersFor(overlap, dark) : null);
        }
      }
    }
    if (pending != null) _drawCommittedBatch(canvas, ink!, pending);
  }

  void _paintActive(ui.Canvas canvas, LiveInk? live, double ratio, bool aligned, ScreenInk? ink) {
    if (live == null) return;
    final tile = live.tile;
    final cache = vello;
    if (canvas is! VelloCanvas && cache != null && (ink == null || aligned && cache.canPaint(tile, ratio))) {
      ink?.flush(canvas);
      _withTransform(canvas, tile.transform, () => cache.paint(canvas, tile, ratio));
      return;
    }
    final content = live.ink.inkFor(overlap, live.dark);
    if (canvas is VelloCanvas) {
      if (content == null) {
        canvas.refused ??= 'live ink';
      } else {
        _withTransform(canvas, tile.transform, () => canvas.drawInk(content));
      }
    } else if (content != null) {
      ink!.add(canvas, content, _placed(tile.transform, _still));
    }
  }

  void _paintSheet(ui.Canvas canvas, FrameOut frame, PageFrameOut? page, List<core.VisibleTile> tiles,
      bool dark, double ratio, LiveInk? live,
      {bool isDesk = false, ScreenInk? ink, bool rough = false, bool aligned = true}) {
    final cards = page?.pinnedEmbeds ?? frame.pinnedEmbeds;
    if (canvas is VelloCanvas) {
      _paintTiles(canvas, tiles, dark, ratio);
    } else {
      final raised = RaisedCards.hasRaisedIn(cards);
      _aroundRaisedLive(canvas, [
        for (final embed in cards)
          if (embed.inkFrom != null && _liveInPass(embed, onDesk: isDesk)) embed.card,
      ], () {
        final selection = frame.selection;
        final pack = packCommittedAxis && ink != null && !rough && !_exporting &&
            frame.spaceKind == SpaceKind.infinite && live == null && cards.isEmpty &&
            selection != null && selection.hasInk && selection.pivot.isEmpty && selection.moved.isEmpty &&
            !_ink.hasFloating && vello is! DirectVelloTiles && vello?.preferGpu == false;
        _paintTiles(canvas, tiles, dark, ratio, ink: ink, rough: rough, pack: pack,
            livePage: !isDesk && !_exporting && page != null && ink != null,
            tail: !raised && page?.activeTransform != null ? live : null, aligned: aligned);
        if (raised) ink?.flush(canvas);
      });
      if (isDesk) {
        final past = _raisedPast(page!);
        if (past.isNotEmpty) {
          _paintRaisedSheet(canvas, -(page.pageId.toInt() + 1), past, page.tiles, dark, shadows: false, countGroups: false);
        }
      } else if (raised) {
        if (page == null) {
          _paintRaisedSheet(canvas, 0, cards, tiles, dark, shadows: true, countGroups: true, paintPaper: _infinitePaperOf(frame));
        } else {
          _paintRaisedSheet(canvas, page.pageId.toInt() + 1, cards, tiles, dark, shadows: true, countGroups: true,
              clipTo: pageRect(page), paintPaper: (canvas) => _paintPagePaper(canvas, page));
        }
      }
    }
    if (page == null || page.activeTransform != null) _paintActive(canvas, live, ratio, aligned, ink);
    ink?.flush(canvas);
  }

  @override
  void update(FrameOut frame) {
    _alive();
    _frame = frame;
    if (frame.activeTransform == null) _liveBands?.clear();
    _liveBands?.reused = 0;
    _lastGlow = _shownGlow;
    _shownGlow = null;
    _lastInkPath = InkPresentationPath.unknown;
    _lastCompositionPath = CompositionPresentationPath.unknown;
    composer?.writing = frame.activeTransform != null || frame.pages.any((page) => page.activeTransform != null);
    _ink.update(frame, pixelRatio);
    if (!_canReuseStillInk(frame)) _dragBackdrop.clear();
    if (_canReuseCommitted(frame)) {
      _backdrop.validate(frame, _ink);
      if (!_ink.hasFloating || frame.selection?.mesh != null || frame.selection?.lifted != null) _floatingRuns.clear();
    } else {
      _clearSelectionInk();
    }
    if (vello != null) {
      if (_patchPicture != null && (_patch == null || frame.changed != null || _ink.lastChangedMeshTiles != 0)) {
        _dropPatch();
      }
      if (frame.changed != null) _edges.clear();
    }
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

  @override
  FrameOut? screenFrame;

  @override
  bool settled(FrameOut frame) =>
      !_ink.inkLost && !(vello?.moving ?? false) && (texts.sharp || !frame.pinned.any((embed) => embed.text));

  @override
  List<Object?> get ownInputs => [
    pixelRatio, overlap, deskColor, embeds.damagedSurface, embeds.theme.shadow, selectionInk, pageInk, pagePaper, pageSheet, pageLine, pageSubtleInk, pageWidthMm, pageHeightMm, texts.typed,
    for (final MapEntry(:key, :value) in assets.entries) ...[key, value],
  ];

  @override
  void invalidateScreen() {
    _liveBands?.clear();
    _raised.clear();
    _dropScreen();
  }

  void _dropScreen() {
    _dragBackdrop.clear();
    _clearSelectionInk();
    _dropPatch();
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
    if (!embeds.prepareMaps(frame, screenFrame, pixelRatio: ratio)) {
      screenFrame = null;
      embeds.frames?.changed(FrameReason.image);
      return;
    }
    _frame = frame;
    _replayCards = frame.replay == null ? null : ReplayCards(frame);
    _above.clear();
    _between.clear();
    _cardsPastEdges = const [];
    _paperCache.beginFrame();
    _screenAbove?.dispose();
    _screenAbove = null;
    _over?.dispose();
    _over = null;
    final upload = screenUpload;
    final v = vello;
    v?.beginScreen();
    if (v case DirectVelloTiles(:final texture?)) texture.openings = _liveCards(frame, raisedOnly: true);
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final floating = _hasFloatingInk(frame);
    final live = _replayCards?.activePage == null ? _ink.liveOf(frame) : null;
    final committed = _tilesOf(frame);
    final covers = committed.isNotEmpty && v?.coversCommittedWithTexture == true;
    final hasRaised = RaisedCards.hasRaised(frame);
    _raisedDeferred = false;
    _shownInk = {
      if (hasRaised && covers)
        for (final piece in v!.addedInk.reversed) piece.id: _ink.before(piece.addedMesh!),
    };
    _raised.beginFrame(
      frame,
      coversTexture: covers,
      textureMoved: v?.pictureMoved != null,
      hasAddedInk: v?.addedInk.isNotEmpty ?? false,
    );
    final path = _FramePath.choose(_ink, committed, live, ratio, deviceAligned,
        infinite: infinite, covers: covers, floating: floating, raised: hasRaised,
        hasComposer: composer != null, livePages: livePages.isNotEmpty);
    if (path != _FramePath.sync || !covers || !infinite || !deviceAligned || live == null) _liveBands?.clear();
    if (path != _FramePath.sync || !_canReuseCommitted(frame) || covers) _clearSelectionInk();
    if (path == _FramePath.ready) {
      if (!floating) _dragBackdrop.clear();
      screenFrame = frame;
      final recorder = covers || floating ? null : ui.PictureRecorder();
      if (recorder == null) upload.invalidate();
      _paintReadyScreen(recorder == null ? canvas : ui.Canvas(recorder), frame, ratio, covers,
          committed: committed, live: live, selectionChrome: selectionChrome);
      if (recorder == null) {
        _over = _takeOver();
      } else {
        final picture = recorder.endRecording();
        upload.hold(frame, picture, over: _takeOver(), ink: lastInkPath, composition: lastCompositionPath);
        canvas.drawPicture(picture);
      }
      return;
    }
    if (viewport.isEmpty || !ratio.isFinite || ratio <= 0) return;
    bool paintNow({required bool keepUpload, bool rough = false}) => _paintSyncScreen(canvas, frame, ratio, deviceAligned,
        committed: committed, live: live, keepUpload: keepUpload, selectionChrome: selectionChrome, rough: rough);
    if (path == _FramePath.sync) {
      if (paintNow(keepUpload: false) || paintNow(keepUpload: false, rough: true)) return;
      _showPrevious(canvas, exact: false);
      return;
    }
    final exact = _submitPages(frame, ratio, live, selectionChrome);
    if (!exact && paintNow(keepUpload: true)) return;
    if (!_showPrevious(canvas, exact: exact)) paintNow(keepUpload: true, rough: true);
  }

  bool _submitPages(FrameOut frame, double ratio, LiveInk? live, bool selectionChrome) {
    final upload = screenUpload;
    final boundedRatio = math.min(
      ratio,
      math.min(8191 / math.max(viewport.width, viewport.height), 4094 / math.sqrt(viewport.width * viewport.height)),
    );
    final sceneCanvas = VelloCanvas(viewport, boundedRatio, upload.ids.idOf, completeFrame: true);
    _paintPages(sceneCanvas, frame, onInk: (_, page, tiles, dark, {isDesk = false}) {
      _paintSheet(sceneCanvas, frame, page, tiles, dark, boundedRatio, live, isDesk: isDesk);
    });
    final selection = frame.selection;
    if (selection != null) {
      if (selectionChrome) _paintSceneOutline(sceneCanvas, selection.outline, boundedRatio);
      if (selection.hasPlacement) {
        sceneCanvas.save();
        sceneCanvas.translate(selection.originX, selection.originY);
        sceneCanvas.rotate(selection.angle);
        sceneCanvas.scale(selection.scale);
        _drawFloating(sceneCanvas, darkPaper: selectionDark(frame));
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
            live != null,
            _hasFloatingInk(frame),
            frame.spaceKind,
            frame.activePageIndex,
            frame.pageCount,
          ),
          [
            for (final embed in frame.floatingEmbeds)
              (embed.id, embed.picture, embed.name, embed.state, embed.damaged, embed.pageWidth, embed.rect.join(',')),
            for (final embed in frame.pinned) (embed.id, embed.picture, embed.textStamp, embed.mapRevision, embed.selected),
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
    upload.trimPageImages();
    return exact;
  }

  bool _showPrevious(ui.Canvas canvas, {required bool exact}) {
    final upload = screenUpload;
    screenFrame = upload.shownFrame;
    if (upload.show(canvas)) {
      if (!exact) vello?.markScreenImperfect();
      if (upload.held case final held?) {
        _lastInkPath = held.ink;
        _lastCompositionPath = held.composition;
        return true;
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
      return true;
    }
    _lastInkPath = InkPresentationPath.unknown;
    return false;
  }

  bool _canReuseStillInk(FrameOut frame) {
    if (frame.spaceKind != SpaceKind.infinite || frame.activeTransform != null) {
      return false;
    }
    if (_hasFloatingInk(frame)) {
      return vello?.coversCommittedWithTexture != true && vello?.directEligible != true && !RaisedCards.hasRaised(frame);
    }
    final previous = screenFrame;
    final cache = vello;
    if (cache != null && (cache is DirectVelloTiles || cache.moving || previous != null && frame.selection == null)) {
      return false;
    }
    return frame.tiles.isNotEmpty && frame.pages.isEmpty && !embeds.memory.hidden &&
        frame.pinnedEmbeds.isEmpty && frame.floatingEmbeds.isEmpty && livePages.isEmpty &&
        (previous == null || !_hasFloatingInk(previous));
  }

  List<BackdropRun> _stillRuns(FrameOut frame, ScreenInk ink) {
    final FrameOut(:tiles) = frame;
    final ratio = ink.ratio;
    final dark = selectionDark(frame);
    final interim = vello?.moving ?? false;
    final runs = <BackdropRun>[];
    var first = 0;
    while (first < tiles.length) {
      final ready = _tileReady(tiles[first], ratio, interim: interim);
      var end = first + 1;
      while (end < tiles.length && _tileReady(tiles[end], ratio, interim: interim) == ready) {
        end++;
      }
      final run = tiles.sublist(first, end);
      runs.add((
        content: ready ? null : [
          viewport, ratio, overlap, dark,
          for (final tile in run) ...[tile.transform, _ink[tile.id]],
        ],
        draw: (canvas) {
          final selection = frame.selection;
          final pack = packCommittedAxis && selection != null && selection.hasInk &&
              selection.pivot.isEmpty && selection.moved.isEmpty && !_ink.hasFloating &&
              vello is! DirectVelloTiles && vello?.preferGpu == false;
          _paintTiles(canvas, run, dark, ratio, ink: ink, pack: pack);
          ink.flush(canvas);
        },
      ));
      first = end;
    }
    return runs;
  }

  bool _cpuBatch(FrameOut frame) {
    if (!reuseCpuInk || _exporting || frame.selection != null || _ink.hasFloating ||
        frame.spaceKind != SpaceKind.infinite || frame.tiles.isEmpty || frame.pages.isNotEmpty ||
        frame.pinnedEmbeds.isNotEmpty || frame.floatingEmbeds.isNotEmpty ||
        livePages.isNotEmpty || embeds.memory.hidden) {
      return false;
    }
    final cache = vello;
    return cache != null && cache is! DirectVelloTiles && !cache.preferGpu && !cache.moving;
  }

  bool _canReuseCommitted(FrameOut frame) {
    if (_cpuBatch(frame)) return true;
    if (frame.spaceKind != SpaceKind.infinite || frame.tiles.isEmpty || frame.pages.isNotEmpty ||
        frame.activeTransform != null || frame.pinnedEmbeds.isNotEmpty || livePages.isNotEmpty ||
        embeds.memory.hidden || screenFrame != null && screenFrame!.mark != frame.mark) {
      return false;
    }
    final selection = frame.selection;
    if (_hasFloatingInk(frame)) {
      return selection!.pivot.length == 2 && selection.moved.length == 2 && _ink.hasFloating;
    }
    if (selection == null && screenFrame != null && _hasFloatingInk(screenFrame!)) return false;
    return vello == null && !_ink.hasFloating &&
        (selection == null || selection.pivot.isEmpty && selection.moved.isEmpty &&
            selection.mesh == null && selection.lifted == null);
  }

  _BackdropPaint _paintCpuBatch(ui.Canvas canvas, FrameOut frame, ScreenInk ink, LiveInk? live, bool aligned) {
    final tiles = frame.tiles;
    final cache = vello!;
    final ratio = ink.ratio;
    final dark = selectionDark(frame);
    var start = 0, end = 0, first = 0;
    for (var i = 0; i <= tiles.length; i++) {
      if (i == tiles.length) {
        if (live != null && !(aligned && cache.canPaint(live.tile, ratio))) break;
      } else if (!cache.canPaint(tiles[i], ratio)) {
        continue;
      }
      if (i - first > end - start) {
        start = first;
        end = i;
      }
      first = i + 1;
    }
    if (start == end) {
      _backdrop.clear();
      _paintSheet(canvas, frame, null, tiles, dark, ratio, live, ink: ink, aligned: aligned);
      return (backdrop: null, work: null);
    }
    if (start > 0) _paintTiles(canvas, tiles.sublist(0, start), dark, ratio, ink: ink);
    final backdrop = _backdrop.paint(canvas, frame, _ink, ink, embeds.memory, (target) {
      _paintTiles(target, tiles.sublist(start, end), dark, ratio, ink: ink);
      ink.flush(target);
    }, batch: (start, end));
    if (end < tiles.length) _paintTiles(canvas, tiles.sublist(end), dark, ratio, ink: ink);
    _paintActive(canvas, live, ratio, aligned, ink);
    ink.flush(canvas);
    return backdrop;
  }

  bool _paintSyncScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio,
    bool deviceAligned, {
    required List<core.VisibleTile> committed,
    required LiveInk? live,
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
    final direct = committed.isNotEmpty && deviceAligned && cache?.coversCommittedWithTexture == true;
    final cpuBatch = !rough && !direct && _cpuBatch(frame);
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
    _BackdropPaint? painted;

    if (rough && !direct) cache?.markScreenImperfect();
    try {
      if (infinite) {
        composed = _paintInfiniteBase(base, frame, ratio);
        if (!direct) {
          void draw(ui.Canvas target) => _paintSheet(target, frame, null, frame.tiles, selectionDark(frame),
              ratio, live, ink: ink, rough: rough, aligned: deviceAligned);
          if (cpuBatch) {
            painted = _paintCpuBatch(under, frame, ink, live, deviceAligned);
          } else if (!rough && !_exporting && cache != null && _canReuseStillInk(frame)) {
            _backdrop.clear();
            _dragBackdrop.paint(under, ink, _stillRuns(frame, ink));
            if (_packFloating && floating && cache is! DirectVelloTiles && !cache.preferGpu && _canReuseCommitted(frame)) {
              ink.floatingRuns = _floatingRuns;
            }
          } else if (!_exporting && !rough && _canReuseCommitted(frame) && live == null &&
              (cache == null || !cache.coversCommittedWithTexture &&
                  !frame.tiles.any((tile) => cache.canPaint(tile, ratio, interim: cache.moving)))) {
            painted = _backdrop.paint(under, frame, _ink, ink, embeds.memory, draw);
            if (floating && (cache == null || _packFloating && cache is! DirectVelloTiles && !cache.preferGpu)) {
              ink.floatingRuns = _floatingRuns;
            }
          } else {
            if (_packFloating && !rough && !_exporting && floating && live == null &&
                cache is! DirectVelloTiles && cache?.preferGpu == false && _canReuseCommitted(frame)) {
              _backdrop.clear();
              ink.floatingRuns = _floatingRuns;
            } else if (!rough) {
              _clearSelectionInk();
            }
            draw(under);
          }
        }
      } else {
        _paintPages(base, frame, over: under, onInk: direct ? null : (canvas, page, shown, dark, {isDesk = false}) {
          _paintSheet(canvas, frame, page, shown, dark, ratio, live,
              isDesk: isDesk, ink: ink, rough: rough, aligned: deviceAligned);
        });
      }
      if (direct) {
        _aroundRaisedLive(under, _liveCards(frame, raisedOnly: true), () => edges = _paintUnderTexture(under, frame, ratio));
        _queueRaisedBetween(frame);
        if (!infinite) _paintCardsPastEdges(frame, ratio);
        _paintAdded(output, frame, ratio);
        if (live != null) {
          _keepToPage(output, frame, live.page, past: _livePast(live), (canvas, _) {
            _paintActive(canvas, live, ratio, deviceAligned, ink);
            final bands = infinite && !rough && !_exporting ? _liveBands : null;
            ink.flush(canvas, drawLive: bands == null ? null : (runs, x, y) => bands.draw(canvas, runs, x, y, ratio));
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
      if (cpuBatch) _backdrop.clear();
      _liveBands?.clear();
      _floatingRuns.clear();
      for (final canvas in {base, under, output}) {
        canvas.restoreToCount(1);
      }
      recorder.endRecording().dispose();
      inkRecorder?.endRecording().dispose();
      _takeOver()?.dispose();
      _between.clear();
      _shownGlow = null;
      return false;
    }
    if (direct && cache != null) {
      _paintTiles(base, committed, false, ratio);
      if (directFloating) cache.paintFloating();
      _screenAbove = inkRecorder!.endRecording();
    }
    final picture = recorder.endRecording();
    screenFrame = frame;
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    _recordInkPath(hasInk: committed.isNotEmpty || live != null || floating);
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
      if (!keepUpload) upload.invalidate();
      picture.dispose();
      _over = _takeOver();
    } else {
      upload.hold(frame, picture, over: _takeOver(), backdrop: painted?.backdrop,
          ink: lastInkPath, composition: lastCompositionPath, retire: !keepUpload);
      painted?.work?.accept();
    }
    if (!direct) _raised.pruneUnused();
    _committedAxisBatches += ink.committedAxisBatches;
    return true;
  }

  void _paintSyncFloating(ui.Canvas canvas, FrameOut frame, SelectionOut selection, ScreenInk ink, {required bool rough}) {
    if (!selection.hasPlacement || !_ink.hasFloating) {
      throw const ScreenInkBudgetExceeded();
    }
    final dark = selectionDark(frame);
    final pose = selection.geometryPose;
    if (_packFloating && !rough && !_exporting && vello is! DirectVelloTiles && vello?.preferGpu != true) {
      final pieces = <(VelloInk, InkPlacement)>[];
      _ink.visitFloating((local, content) {
        if (content?.inkFor(overlap, dark) case final geometry?) {
          pieces.add((geometry, _placed(local ?? RetainedInk.identity, pose)));
        }
      });
      final previous = screenFrame?.selection;
      if (previous != null && (selection.angle != previous.angle || selection.scale != previous.scale ||
          selection.stretch != previous.stretch)) {
        ink.floatingRuns?.clear();
        ink.floatingRuns = null;
      }
      if (packAxisSelection && ink.tryDrawAxisSelection(canvas, pieces)) {
        _axisSelections++;
        return;
      }
      if (ink.tryDrawSelection(canvas, pieces)) return;
    }
    if (ink.floatingRuns != null) {
      var layers = 0;
      var separate = false;
      _ink.visitFloating((_, content) {
        if (content?.inkFor(overlap, dark) case final geometry?) {
          layers += geometry.layers.length;
          separate = separate || geometry.layers.any((layer) => layer.blend != ui.BlendMode.srcOver);
        }
      });
      if (separate && layers > 1) {
        ink.floatingRuns!.clear();
        ink.floatingRuns = null;
      }
    }
    _ink.visitFloating((local, content) {
      if (content?.inkFor(overlap, dark) case final geometry?) {
        ink.add(canvas, geometry, _placed(local ?? RetainedInk.identity, pose), marks: rough ? content!.highlightersFor(overlap, dark) : null);
      }
    });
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


  bool _paintInfiniteBase(ui.Canvas canvas, FrameOut frame, double ratio) {
    final paper = frame.infinitePaper;
    VelloScene? background(ui.Canvas canvas, [PaperCache? cache]) {
      VelloScene? dots;
      if (paper != null && !viewport.isEmpty) {
        dots = cache?.record(viewport, ratio, paper, frame.infinitePattern);
        if (dots == null) _paperCache.paintInfinite(canvas, viewport, paper, frame.infinitePattern);
      }
      _paintEmbeds(canvas, _baseEmbeds(frame.pinnedEmbeds));
      return dots;
    }

    if (_composed(canvas, ratio, background)) return true;
    background(canvas);
    return false;
  }

  void _paintReadyScreen(
    ui.Canvas canvas,
    FrameOut frame,
    double ratio,
    bool covers, {
    required List<core.VisibleTile> committed,
    required LiveInk? live,
    bool selectionChrome = true,
  }) {
    final infinite = frame.spaceKind == SpaceKind.infinite;
    final tiles = vello;
    final composed = infinite && _paintInfiniteBase(canvas, frame, ratio);
    _lastCompositionPath = composed
        ? CompositionPresentationPath.velloComposed
        : CompositionPresentationPath.flutterPaper;
    final ink = _overPages(canvas);
    if (!infinite) {
      _paintPages(canvas, frame, over: ink, onInk: covers ? null : (canvas, page, shown, dark, {isDesk = false}) {
        _paintSheet(canvas, frame, page, shown, dark, ratio, live, isDesk: isDesk);
      });
    }
    var edges = false;
    if (covers || tiles?.canPaintFloating == true) {
      _aroundRaisedLive(ink, _liveCards(frame, raisedOnly: true), () => edges = _paintUnderTexture(ink, frame, ratio));
    }
    if (tiles != null) {
      if (covers) {
        _aroundRaisedLive(ink, _liveCards(frame, raisedOnly: true), () => _paintTiles(ink, committed, false, ratio));
      } else if (infinite) {
        _paintSheet(ink, frame, null, committed, selectionDark(frame), ratio,
            tiles.leftToTexture ? null : live);
      }
      if (covers) _queueRaisedBetween(frame);
      if (covers && !infinite) _paintCardsPastEdges(frame, ratio);
      if (tiles.addedInk.isNotEmpty) _above.add((canvas) => _paintAdded(canvas, frame, ratio));
      if (live != null && (covers || infinite && tiles.leftToTexture)) {
        void paintActive(ui.Canvas canvas) => _paintActive(canvas, live, ratio, true, null);
        if (tiles.leftToTexture) {
          _above.add((canvas) => _keepToPage(canvas, frame, live.page, past: _livePast(live), (canvas, _) => paintActive(canvas)));
        } else if (_replayCards?.activeDesk != null) {
          _keepToPage(ink, frame, live.page, past: false, (canvas, _) => paintActive(canvas));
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
      hasInk: committed.isNotEmpty || live != null || _hasFloatingInk(frame),
      composedPath: edges ? VelloPresentationPath.mixed : null,
    );
    if (!covers) _raised.pruneUnused();
  }

  @override
  bool get leftBetween => _between.isNotEmpty || (_shownGlow?.floating.isNotEmpty ?? false);

  @override
  void paintBetween(ui.Canvas canvas) {
    try {
      for (final paint in _between) {
        paint(canvas);
      }
    } finally {
      for (final layer in _raisedDesk.values) {
        layer.picture.dispose();
      }
      _raisedDesk.clear();
    }
    if (_raisedDeferred) {
      _raisedDeferred = false;
      _raised.pruneUnused();
    }
    if (_shownGlow case (:final floating, pose: (final x, final y, final xx, final xy, final yx, final yy), stretch: _)?) {
      canvas.transform(Matrix4(xx, yx, 0, 0, xy, yy, 0, 0, 0, 0, 1, 0, x, y, 0, 1).storage);
      paintGlow(canvas, floating);
    }
  }

  static bool _within(ui.Rect inner, ui.Rect outer) =>
      inner.left >= outer.left && inner.top >= outer.top && inner.right <= outer.right && inner.bottom <= outer.bottom;

  List<core.VisibleTile> _tilesOf(FrameOut frame) => frame.spaceKind == SpaceKind.infinite
      ? frame.tiles
      : [for (final page in frame.pages) ...page.tiles];

  static ui.Rect _placedBox((core.Transform, TileInk) ink) {
    final (core.Transform(:scale, :translateX, :translateY), picture) = ink;
    final box = picture.box;
    return ui.Rect.fromLTRB(box.left * scale + translateX, box.top * scale + translateY,
        box.right * scale + translateX, box.bottom * scale + translateY);
  }

  bool _livePast(LiveInk live) =>
      live.page != null && _replayCards?.activeDesk == null && !_within(_placedBox((live.tile.transform, live.ink)), live.page!);

  void _keepToPage(ui.Canvas canvas, FrameOut frame, ui.Rect? page, void Function(ui.Canvas, bool faint) paint, {required bool past}) {
    if (page == null) return paint(canvas, false);
    if (past) {
      canvas.save();
      _clipOut(canvas, frame.pages);
      _clipOutRepairs(canvas, frame, _cardsPastEdges);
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
      canvas.clipRect(pageRect(page), clipOp: ui.ClipOp.difference);
    }
  }

  void _aroundRaisedLive(ui.Canvas canvas, List<ui.RRect> cards, void Function() paint) {
    canvas.save();
    clipOutCards(canvas, cards, viewport);
    paint();
    canvas.restore();
  }

  bool _liveInPass(EmbedFrame embed, {required bool onDesk}) => livePages.contains(embed.id) && !(onDesk && embed.pdf);

  void _clipOutRepairs(ui.Canvas canvas, FrameOut frame, List<ui.Rect> repairs) {
    if (repairs.isEmpty) return;
    final holes = _liveCards(frame, onDesk: true).where((hole) => repairs.any(hole.outerRect.overlaps));
    if (holes.isEmpty) {
      for (final card in repairs) {
        canvas.clipRect(card, clipOp: ui.ClipOp.difference, doAntiAlias: false);
      }
      return;
    }
    final covered = ui.Path();
    for (final card in repairs) {
      covered.addRect(card);
    }
    final live = ui.Path();
    for (final hole in holes) {
      live.addRRect(hole);
    }
    final outside = ui.Path.combine(ui.PathOperation.difference, ui.Path()..addRect(ui.Offset.zero & viewport), covered);
    canvas.clipPath(ui.Path.combine(ui.PathOperation.union, outside, live), doAntiAlias: false);
  }

  Iterable<ui.Rect> _deskParts(ui.Rect area, List<PageFrameOut> pages) {
    var parts = [area];
    for (final page in pages) {
      final sheet = pageRect(page);
      if (!area.overlaps(sheet)) continue;
      parts = [
        for (final part in parts)
          if (part.intersect(sheet) case final cut when !cut.isEmpty) ...[
            if (part.top < cut.top) ui.Rect.fromLTRB(part.left, part.top, part.right, cut.top),
            if (cut.bottom < part.bottom) ui.Rect.fromLTRB(part.left, cut.bottom, part.right, part.bottom),
            if (part.left < cut.left) ui.Rect.fromLTRB(part.left, cut.top, cut.left, cut.bottom),
            if (cut.right < part.right) ui.Rect.fromLTRB(cut.right, cut.top, part.right, cut.bottom),
          ] else part,
      ];
    }
    return parts;
  }

  List<ui.RRect> _liveCards(FrameOut frame, {bool raisedOnly = false, bool onDesk = false}) {
    if (livePages.isEmpty) return const [];
    bool included(EmbedFrame embed) => _liveInPass(embed, onDesk: onDesk) && (!raisedOnly || embed.inkFrom != null);
    late final holes = _liveCards(frame, onDesk: true);
    return [
      for (final embed in frame.pinnedEmbeds)
        if (included(embed)) embed.card,
      for (final page in frame.pages)
        for (final embed in page.pinnedEmbeds)
          if (included(embed))
            if (!embed.pdf) embed.card
            else ...[
              if (embed.pictureRect.overlaps(pageRect(page))) _sheetCard(embed.card, pageRect(page)),
              if (raisedOnly && page.hasOverflow && !_within(embed.pictureRect, pageRect(page)))
                for (final hole in holes)
                  if (embed.pictureRect.intersect(hole.outerRect) case final area when !area.isEmpty)
                    for (final part in _deskParts(area, frame.pages)) _sheetCard(embed.card, part),
            ],
    ];
  }

  ui.RRect _sheetCard(ui.RRect card, ui.Rect sheet) {
    if (_within(card.outerRect, sheet)) return card;
    final rect = card.outerRect.intersect(sheet);
    return ui.RRect.fromRectAndCorners(rect,
      topLeft: rect.topLeft == card.outerRect.topLeft ? card.tlRadius : ui.Radius.zero,
      topRight: rect.topRight == card.outerRect.topRight ? card.trRadius : ui.Radius.zero,
      bottomLeft: rect.bottomLeft == card.outerRect.bottomLeft ? card.blRadius : ui.Radius.zero,
      bottomRight: rect.bottomRight == card.outerRect.bottomRight ? card.brRadius : ui.Radius.zero,
    );
  }

  void _paintCardsPastEdges(FrameOut frame, double ratio) {
    if (vello?.textureOutdated ?? false) return;
    final beyond = [
      for (final page in frame.pages)
        for (final embed in _embedsPast(page))
          if (!_liveInPass(embed, onDesk: true)) embed.card,
    ];
    if (beyond.isEmpty) return;
    final live = _ink.liveOf(frame);
    final past = [
      for (final (:page, dark: _, :inks) in _ink.sheetsOf(frame))
        for (final ink in inks)
          if (_placedBox(ink) case final box when !_within(box, page!)) box,
      if (live != null && _livePast(live)) _placedBox((live.tile.transform, live.ink)),
    ];
    final cards = _cardsPastEdges = [
      for (final card in beyond)
        if (card.outerRect case final box when past.any(box.overlaps))
          ui.Rect.fromLTRB((box.left * ratio).floor() / ratio, (box.top * ratio).floor() / ratio,
              (box.right * ratio).ceil() / ratio, (box.bottom * ratio).ceil() / ratio),
    ];
    if (cards.isEmpty) return;
    final added = _shownInk.isEmpty ? const <core.VisibleTile>[] : vello!.addedInk;
    _between.add((canvas) {
      for (final card in cards) {
        canvas
          ..save()
          ..clipRect(card, doAntiAlias: false);
        _clipOut(canvas, frame.pages);
        clipOutCards(canvas, _liveCards(frame, onDesk: true), viewport);
        _paintDesk(canvas, frame, onInk: (canvas, page, tiles, dark, {isDesk = false}) {
          final part = card.intersect(ui.Offset.zero & viewport);
          final layer = _raisedDesk[page.pageId];
          final overlay = layer != null && layer.repairs.contains(card) ? layer.picture : null;
          final inks = [
            for (final tile in tiles)
              if ((overlay == null ? _ink[tile.id] : _shownTile(tile.id)) case final picture?)
                (tile.transform, picture),
          ];
          if (overlay != null) {
            if (inks.isNotEmpty) _paintPart(canvas, part, inks, dark, ratio);
            canvas.drawPicture(overlay);
            inks.clear();
            for (final piece in added) {
              if (tiles.any((tile) => tile.id == piece.id)) {
                inks.add((piece.transform, _ink.looseInk(piece.addedMesh!, piece.addedStyles)));
              }
            }
          }
          if (page.activeTransform case final transform?) {
            inks.add((transform, _ink.activeInk(page.activeMesh, page.activeStyle, page.activeFill)));
          }
          if (inks.isNotEmpty) _paintPart(canvas, part, inks, dark, ratio);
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

  _ShownGlow _glowOn(VelloTiles texture, FrameOut frame) {
    final dark = selectionDark(frame);
    if (_lastGlow case final last?) {
      if (texture.draggedPose case (final x, final y, final xx, final xy, final yx, final yy)) {
        final (sx, sy) = last.stretch;
        return (floating: last.floating, pose: (x, y, xx / sx, xy / sy, yx / sx, yy / sy), stretch: last.stretch);
      }
    }
    final selection = frame.selection;
    if (!texture.showsFloating || selection == null || !selection.hasPlacement) {
      return (floating: const [], pose: _still, stretch: (1, 1));
    }
    return (
      floating: _ink.floatingGlow(dark),
      pose: selection.geometryPose,
      stretch: (selection.stretch?.x ?? 1, selection.stretch?.y ?? 1),
    );
  }

  ui.Path? _darkenRegions(List<SheetInk> sheets, double ratio) {
    final view = ui.Offset.zero & viewport;
    ui.Path? regions;
    for (final (:page, :dark, :inks) in sheets) {
      if (dark) continue;
      final area = page?.intersect(view) ?? view;
      ui.Rect? pens;
      for (final (t, picture) in inks) {
        final box = _placedBox((t, picture)).inflate(1 / ratio);
        if (!area.overlaps(box)) continue;
        if (picture.highlightersFor(overlap, dark).isEmpty) {
          pens = pens?.expandToInclude(box) ?? box;
          continue;
        }
        final ink = picture.inkFor(overlap, dark)!;
        final bounds = ink.contourBounds;
        for (final layer in ink.layers) {
          for (var i = layer.contourStart * 4; i < layer.contourEnd * 4; i += 4) {
            final rect = ui.Rect.fromLTRB(
              bounds[i] * t.scale + t.translateX,
              bounds[i + 1] * t.scale + t.translateY,
              bounds[i + 2] * t.scale + t.translateX,
              bounds[i + 3] * t.scale + t.translateY,
            ).inflate(1 / ratio);
            if (layer.blend == ui.BlendMode.srcOver) {
              pens = pens?.expandToInclude(rect) ?? rect;
            } else if (layer.blend == ui.BlendMode.darken && pens != null) {
              final part = rect.intersect(pens).intersect(area);
              if (part.isEmpty) continue;
              (regions ??= ui.Path()).addRect(ui.Rect.fromLTRB(
                (part.left * ratio).floor() / ratio, (part.top * ratio).floor() / ratio,
                (part.right * ratio).ceil() / ratio, (part.bottom * ratio).ceil() / ratio,
              ));
            }
          }
        }
      }
    }
    return regions;
  }

  bool _paintUnderTexture(ui.Canvas canvas, FrameOut frame, double ratio) {
    final texture = vello!;
    final kept = texture.keptByTexture;
    _shownGlow = _glowOn(texture, frame);
    canvas.save();
    final patch = _patch;
    if (kept != null) canvas.clipRect(kept, doAntiAlias: false);
    if (patch != null) canvas.clipRect(patch, clipOp: ui.ClipOp.difference, doAntiAlias: false);
    if (texture case DirectVelloTiles(texture: final direct?)) {
      if (direct.exactMain && overlap == HighlighterOverlap.blend &&
          texture.glow.any((sheet) => sheet.$2.isNotEmpty) && !_missesInk(frame)) {
        final sheets = _ink.sheetsOf(frame);
        if (_darkenRegions(sheets, ratio) case final regions?) {
          final outside = ui.Path.combine(ui.PathOperation.difference, ui.Path()..addRect(ui.Offset.zero & viewport), regions);
          canvas.save();
          canvas.clipPath(regions, doAntiAlias: false);
          _paintSheets(canvas, frame, regions.getBounds(), sheets, ratio);
          canvas.restore();
          direct.orderedInkClip = outside;
          canvas.clipPath(outside, doAntiAlias: false);
        }
      }
    }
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
        _paintSheets(part, frame, patch, _ink.sheetsOf(frame), ratio);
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
    List<SheetInk>? sheets;
    final rendered = _edges.paint(
      canvas,
      mark: frame.mark,
      kept: kept,
      viewport: viewport,
      ratio: ratio,
      look: (viewport, ratio, overlap),
      draw: (canvas, part, nudge) => _paintSheets(canvas, frame, part, sheets ??= _nudged(_ink.sheetsOf(frame), nudge), ratio),
    );
    if (_missesInk(frame)) _edges.clear();
    return rendered || patch != null;
  }

  static Map<BigInt, bool> _darkPages(FrameOut frame) => {
    if (frame.infinitePaper case final paper?) BigInt.zero: isDarkPaper(paper.paperColor),
    for (final page in frame.pages) page.pageId: isDarkPaper(page.paper.paperColor),
  };

  bool _missesInk(FrameOut frame) =>
      frame.tiles.any((tile) => _ink[tile.id] == null) ||
      frame.pages.any((page) => page.tiles.any((tile) => _ink[tile.id] == null));

  static List<SheetInk> _nudged(List<SheetInk> sheets, ui.Offset by) => by == ui.Offset.zero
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

  bool _paintSheets(ui.Canvas canvas, FrameOut frame, ui.Rect part, List<SheetInk> sheets, double ratio) {
    var rendered = false;
    for (final (:page, :dark, :inks) in sheets) {
      final past = page == null ? const <(core.Transform, TileInk)>[] : [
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
    _paintSheets(canvas, frame, vello!.keptByTexture ?? ui.Offset.zero & viewport, _ink.sheetsOf(frame, added: added), ratio);
    canvas.restore();
  }

  bool _paintPart(ui.Canvas canvas, ui.Rect part, List<(core.Transform, TileInk)> inks, bool dark, double ratio) {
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
      final rough = _roughInk(ratio, part);
      for (final (t, picture) in inks) {
        if (picture.inkFor(overlap, dark) case final content?) {
          rough.add(canvas, content, _placed(t, _still), marks: picture.highlightersFor(overlap, dark));
        }
      }
      rough.flush(canvas);
      canvas.restore();
      return true;
    }
  }

  void _drawFloating(VelloCanvas canvas, {required bool darkPaper}) {
    _ink.visitFloating((t, content) {
      final ink = content?.inkFor(overlap, darkPaper);
      if (ink == null) {
        canvas.refused ??= 'missing floating ink';
      } else if (t == null) {
        canvas.drawInk(ink);
      } else {
        _withTransform(canvas, t, () => canvas.drawInk(ink));
      }
    });
  }

  void _paintSceneOutline(VelloCanvas canvas, Float32List outline, double ratio) {
    if (outline.length < 4) {
      _outlineImage?.image.dispose();
      _outlineImage = null;
      return;
    }
    final key = '${selectionInk.toARGB32()}:${outline.join(',')}';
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

  static bool _hasFloatingInk(FrameOut frame) => frame.selection?.hasFloatingInk ?? false;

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
      final rect = pageRect(page);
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
      if (onInk == null) continue;
      if (over == null || over == canvas) {
        _paintPageEdge(canvas, page);
      } else {
        over.save();
        clipOutCards(over, _liveCards(frame), viewport);
        _paintPageEdge(over, page);
        over.restore();
      }
    }
  }

  void _paintDesk(ui.Canvas canvas, FrameOut frame, {required _OnInk? onInk, ui.Canvas? over}) {
    if (!viewport.isEmpty) canvas.drawRect(ui.Offset.zero & viewport, ui.Paint()..color = deskColor);
    for (final page in frame.pages) {
      if (identical(page, _replayCards?.activeDesk)) continue;
      final rect = pageRect(page);
      final embeds = _embedsPast(page);
      final raisedPast = onInk == null ? const <EmbedFrame>[] : _raisedPast(page);
      final tiles = [
        if (onInk != null && page.hasOverflow)
          for (final tile in page.tiles)
            if (_ink[tile.id] case final picture when picture == null || !_within(_placedBox((tile.transform, picture)), rect)) tile,
      ];
      final live = onInk != null &&
          page.activeTransform != null &&
          !_within(_placedBox((page.activeTransform!, _ink.activeInk(page.activeMesh, page.activeStyle, page.activeFill))), rect);
      if (embeds.isEmpty && raisedPast.isEmpty && tiles.isEmpty && !live) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      _paintFaint(canvas, (canvas) {
        if (embeds.isNotEmpty) _paintEmbeds(canvas, _baseEmbeds(page.pinnedEmbeds, onDesk: true), shadows: false, deskSheet: rect);
        onInk?.call(canvas, page, tiles, dark, isDesk: true);
      });
      if (onInk == null || over == null || over == canvas) continue;
      for (final embed in embeds.where((embed) => _liveInPass(embed, onDesk: true))) {
        over
          ..save()
          ..clipRRect(embed.card)
          ..clipRect(rect, clipOp: ui.ClipOp.difference);
        _paintFaint(over, (over) => onInk(over, page, tiles, dark, isDesk: true));
        over.restore();
      }
    }
  }

  void _paintPagePaper(ui.Canvas canvas, PageFrameOut page) => _paperCache.paintPage(
    canvas,
    viewport,
    pageRect(page),
    page.paper,
    pageWidthMm,
    pageHeightMm,
    image: page.paper.imageAssetId != null ? assets[page.paper.imageAssetId!] : null,
  );

  void Function(ui.Canvas canvas)? _infinitePaperOf(FrameOut frame) => switch (frame.infinitePaper) {
    final paper? => (canvas) => _paperCache.paintInfinite(canvas, viewport, paper, frame.infinitePattern),
    null => null,
  };

  bool _isPatched(EmbedFrame embed, {bool onDesk = false}) =>
      embed.inkFrom != null && !_liveInPass(embed, onDesk: onDesk);

  List<EmbedFrame> _baseEmbeds(List<EmbedFrame> embeds, {bool onDesk = false}) =>
      RaisedCards.hasRaisedIn(embeds) ? [for (final embed in embeds) if (!_isPatched(embed, onDesk: onDesk)) embed] : embeds;

  List<EmbedFrame> _embedsPast(PageFrameOut page) => [
    if (page.hasOverflow && _replayCards?.desk.containsKey(page.pageId) != true)
      for (final embed in page.pinnedEmbeds)
        if (!_isPatched(embed, onDesk: true) && !_within(embed.card.outerRect, pageRect(page))) embed,
  ];

  List<EmbedFrame> _raisedPast(PageFrameOut page) => [
    if (page.hasOverflow && _replayCards?.desk.containsKey(page.pageId) != true)
      for (final embed in page.pinnedEmbeds)
        if (embed.inkFrom != null && !_within(embed.card.outerRect, pageRect(page))) embed,
  ];

  TileInk? _shownTile(BigInt id) => _shownInk.containsKey(id) ? _shownInk[id] : _ink[id];

  RaisedTileInk? _raisedInkOf(BigInt id) {
    final retained = _shownTile(id);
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
    embeds: _replayCards == null ? embeds : [for (final card in embeds) if (!_replayCards!.raised.contains(card.id)) card],
    tiles: tiles,
    livePages: pageId < 0 ? {for (final embed in embeds) if (_liveInPass(embed, onDesk: true)) embed.id} : livePages,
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
    theme: this.embeds.theme,
    paintCard: (canvas, frame, {required shadows}) => _paintCard(canvas, frame, shadows: shadows, onDesk: pageId < 0),
    paintTexts: (canvas, frames) => _paintTexts(canvas, [for (final frame in frames) if (frame.id != texts.typed) frame]),
  );

  void _queueRaisedBetween(FrameOut frame) {
    if (!RaisedCards.hasRaised(frame)) return;
    _raisedDeferred = true;
    if (frame.spaceKind == SpaceKind.infinite) {
      final dark = selectionDark(frame);
      _between.add((canvas) => _paintRaisedSheet(canvas, 0, frame.pinnedEmbeds, frame.tiles, dark, shadows: true, countGroups: true, paintPaper: _infinitePaperOf(frame)));
      return;
    }
    for (final page in frame.pages) {
      if (!RaisedCards.hasRaisedIn(page.pinnedEmbeds)) continue;
      final rect = pageRect(page);
      if (rect.isEmpty) continue;
      final dark = isDarkPaper(page.paper.paperColor);
      final past = _raisedPast(page);
      _between.add((canvas) {
        if (past.isNotEmpty) {
          canvas.save();
          _clipOut(canvas, frame.pages);
          void paint(ui.Canvas c) => _paintRaisedSheet(c, -(page.pageId.toInt() + 1), past, page.tiles, dark, shadows: false, countGroups: false);
          final repairs = [
            for (final card in _cardsPastEdges)
              if (past.any((embed) => card.overlaps(embed.card.outerRect))) card,
          ];
          if (repairs.isNotEmpty) {
            final recorder = ui.PictureRecorder();
            paint(ui.Canvas(recorder));
            final picture = recorder.endRecording();
            _raisedDesk[page.pageId] = (picture: picture, repairs: repairs);
            _clipOutRepairs(canvas, frame, repairs);
            _paintFaint(canvas, (c) => c.drawPicture(picture));
          } else {
            _paintFaint(canvas, paint);
          }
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
    final rect = pageRect(page);
    canvas
      ..drawRect(rect.translate(0, 2.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.07))
      ..drawRect(rect.translate(0, 1.0), ui.Paint()..color = Colors.black.withValues(alpha: 0.05));
    if (!roundEmbeds) return;
    for (final embed in page.pinnedEmbeds.where((embed) => !embed.text && !embed.mindMap && !_isPatched(embed))) {
      paintCardShadow(canvas, embed.card, viewport, embeds.theme);
    }
  }

  static void _paintPageEdge(ui.Canvas canvas, PageFrameOut page) => canvas.drawRect(
    pageRect(page),
    ui.Paint()
      ..color = pageEdgeColor(darkPaper: isDarkPaper(page.paper.paperColor))
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1.0,
  );

  bool _composed(ui.Canvas canvas, double pixelRatio, VelloScene? Function(ui.Canvas, PaperCache) paint) {
    final composer = this.composer;
    if (composer == null || viewport.isEmpty || !_fitsImage(viewport, pixelRatio)) return false;
    final recording = VelloCanvas(viewport, pixelRatio, composer.idOf);
    final paper = paint(recording, _paperCache);
    final scene = recording.finish(paper: paper);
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
    if (!_disposed) _paperCache.clear();
    _dragBackdrop.clear();
    _clearSelectionInk();
    for (final image in _damagedImages.values) {
      image.dispose();
    }
    _damagedImages.clear();
    screenUpload.trimPageImages(keep: 0);
    texts.relieve();
    _raised.clear();
    screenUpload.invalidate();
    _outlineImage?.image.dispose();
    _outlineImage = null;
  }

  @visibleForTesting
  int get debugImageBytes => screenUpload.imageBytes;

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
      canvas.drawLine(box.topCenter, top, ui.Paint()
        ..color = Colors.white
        ..strokeWidth = 3.5);
      canvas.drawLine(
        box.topCenter,
        top,
        ui.Paint()
          ..color = selectionInk
          ..strokeWidth = 1.5,
      );
      _handle(canvas, top, 16, Icons.rotate_right);
    }
    _handle(canvas, center, 16, Icons.open_with);
    canvas.restore();
  }

  void paintReplayActive(ui.Canvas canvas, PageFrameOut page, bool desk) {
    final ink = (page.activeTransform!, _ink.activeInk(page.activeMesh, page.activeStyle, page.activeFill));
    final bounds = _placedBox(ink);
    final sheet = pageRect(page);
    if (desk && _within(bounds, sheet)) return;
    final view = ui.Offset.zero & viewport;
    final part = bounds.inflate(1).intersect(desk ? view : sheet.intersect(view));
    if (!part.isEmpty) _paintPart(canvas, part, [ink], isDarkPaper(page.paper.paperColor), pixelRatio);
  }

  void paintReplayCard(ui.Canvas canvas, EmbedFrame frame, bool desk) {
    if (!_liveInPass(frame, onDesk: desk)) _paintCard(canvas, frame, shadows: !desk, onDesk: desk);
  }

  void _paintCard(ui.Canvas canvas, EmbedFrame frame, {required bool shadows, bool onDesk = false}) {
    if (frame.mindMap) {
      if (canvas is VelloCanvas) {
        canvas.refused ??= 'mind map';
        return;
      }
      embeds.paintMap(canvas, frame, pixelRatio, overlap);
      return;
    }
    if (frame.text) {
      _paintTexts(canvas, [if (frame.id != texts.typed) frame]);
      return;
    }
    if (frame.sound case final sound?) {
      if (_exporting) {
        paintRecorderRest(canvas, (frame.name, sound.$2), frame.pictureRect);
      } else if (roundEmbeds && shadows) {
        paintCardShadow(canvas, frame.card, viewport, embeds.theme);
      }
      return;
    }
    if (frame.page) {
      final rect = frame.pictureRect;
      final card = frame.card;
      if (roundEmbeds && shadows) paintCardShadow(canvas, card, viewport, embeds.theme);
      canvas.save();
      if (roundEmbeds) canvas.clipRRect(card);
      if (frame.id == texts.typed) {
        canvas.drawRect(rect, ui.Paint()..color = pagePaper);
      } else {
        _paintTypedPage(canvas, frame);
      }
      canvas.restore();
      return;
    }
    final rect = frame.pictureRect;
    final card = frame.card;
    if (roundEmbeds && shadows) paintCardShadow(canvas, card, viewport, embeds.theme);
    canvas.save();
    if (roundEmbeds) canvas.clipRRect(card);
    if (onDesk && !_exporting && frame.pdf && !frame.fullLength && !frame.damaged && livePages.contains(frame.id) &&
        embeds.paintPdfOverflow?.call(canvas, frame.id, pinnedOnPixels(rect, pixelRatio)) == true) {
      canvas.restore();
      return;
    }
    if (frame.fullLength) {
      embeds.paintColumn?.call(canvas, frame.id, rect, viewport, pixelRatio);
    } else if (canvas is VelloCanvas && canvas.completeFrame && (frame.damaged || embeds.failed(frame.picture))) {
      _paintSceneDamaged(canvas, rect, frame.picture);
    } else if (frame.kind == EmbedKind.visual) {
      embeds.paintVisual(canvas, pinnedOnPixels(rect, pixelRatio), frame.picture,
          pageWidth: frame.pageWidth, damaged: frame.damaged, pixelRatio: pixelRatio);
    } else {
      embeds.paint(canvas, rect, frame.picture,
          pageWidth: frame.kind.windowed ? frame.pageWidth : null, damaged: frame.damaged, pixelRatio: pixelRatio);
    }
    canvas.restore();
  }

  void _paintEmbeds(ui.Canvas canvas, List<EmbedFrame> frames, {bool shadows = true, ui.Rect? overPdf, ui.Rect? deskSheet}) {
    for (final (index, frame) in frames.indexed) {
      if (frame.text) {
        if (index == 0 || !frames[index - 1].text) {
          _paintTexts(canvas, [for (final next in frames.skip(index).takeWhile((next) => next.text)) if (next.id != texts.typed) next]);
        }
        continue;
      }
      if (overPdf != null && (!frame.pictureRect.overlaps(overPdf) || frame.pdf && livePages.contains(frame.id))) {
        if (roundEmbeds && shadows && !frame.mindMap) paintCardShadow(canvas, frame.card, viewport, embeds.theme);
      } else {
        _paintCard(canvas, frame, shadows: shadows, onDesk: deskSheet != null && !_within(frame.pictureRect, deskSheet));
      }
    }
  }

  void _paintTypedPage(ui.Canvas canvas, EmbedFrame frame) {
    final far = frame.pictureRect.width < typedPageFarThreshold;
    ui.Image? imageOf(int id, double side) => embeds.lookup(id, side, pixelRatio);
    if (canvas is! VelloCanvas) {
      return texts.paintPage(
        canvas,
        frame,
        viewport,
        ink: pageInk,
        paper: pagePaper,
        sheetColor: pageSheet,
        lineColor: pageLine,
        subtleInk: pageSubtleInk,
        imageOf: imageOf,
        farPreview: far,
      );
    }
    if (!canvas.completeFrame) {
      canvas.refused ??= 'page';
      return;
    }
    final (width, height) = (canvas.width, canvas.height);
    final layout = texts.pageOf(frame, ink: pageInk, paper: pagePaper, sheetColor: pageSheet,
        lineColor: pageLine, subtleInk: pageSubtleInk);
    final images = layout == null ? '' : texts.pageImageKey(layout, frame, viewport, imageOf, farPreview: far);
    final key = 'page:${width}x$height:${viewport.width}x${viewport.height}:${frame.id} ${frame.name} ${frame.textStamp} ${texts.showsMarkdown(frame.id)} ${frame.pageWidth} ${frame.rect} '
        '${pageInk.toARGB32()} ${pagePaper.toARGB32()} ${pageSheet.toARGB32()} ${pageLine.toARGB32()} '
        '${pageSubtleInk.toARGB32()} $far $pixelRatio $images';
    screenUpload.drawPageImage(key, canvas, viewport, (area) => texts.pagePicture(
      frame,
      viewport,
      width,
      height,
      area: area,
      ink: pageInk,
      paper: pagePaper,
      sheetColor: pageSheet,
      lineColor: pageLine,
      subtleInk: pageSubtleInk,
      imageOf: imageOf,
      farPreview: far,
    ), bounds: roundEmbeds ? () => frame.pictureRect : null);
  }

  void _paintTexts(ui.Canvas canvas, List<EmbedFrame> frames) {
    if (roundEmbeds) {
      for (final frame in frames) {
        if (texts.of(frame)?.background != null) paintCardShadow(canvas, frame.card, viewport, embeds.theme);
      }
    }
    if (canvas is! VelloCanvas) return texts.paint(canvas, frames, viewport, pixelRatio);
    if (!canvas.completeFrame) {
      canvas.refused ??= 'text';
      return;
    }
    if (frames.isEmpty) return;
    final (width, height) = (canvas.width, canvas.height);
    final key = [
      width, height, viewport.width, viewport.height, canvas.pixelRatio,
      for (final frame in frames) '${frame.id} ${frame.textStamp} ${texts.showsMarkdown(frame.id)} ${frame.pageWidth} ${frame.rect}',
    ].join(',');
    screenUpload.drawPageImage(key, canvas, viewport, (area) => texts.picture(frames, viewport, width, height, area: area),
        bounds: () => texts.pictureBounds(frames));
  }

  void _paintSceneDamaged(VelloCanvas canvas, ui.Rect rect, int assetId) {
    if (rect.isEmpty) return;
    canvas.drawRect(rect, ui.Paint()..color = embeds.damagedSurface);
    final width = math.min(rect.width, 240.0);
    final height = math.min(rect.height, 240.0);
    final scale = math.min(pixelRatio, 2.0);
    final key = (width, height, scale, assetId < 0, embeds.damagedSurface, embeds.theme.ink);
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
    canvas.drawPath(_selectionOutline(outline), ui.Paint()..color = selectionInk.withValues(alpha: 0.05));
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
    canvas.drawPath(dashes, ui.Paint()
      ..color = Colors.white
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 3.5);
    canvas.drawPath(
      dashes,
      ui.Paint()
        ..color = selectionInk
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  final _icons = <IconData, TextPainter>{};

  void _handle(ui.Canvas canvas, ui.Offset at, double radius, IconData? icon) {
    canvas.drawCircle(at, radius, ui.Paint()..color = Colors.white);
    canvas.drawCircle(
      at,
      radius,
      ui.Paint()
        ..color = selectionInk
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    if (icon == null) return;
    if (_icons[icon]?.text?.style?.color != selectionInk) _icons.remove(icon)?.dispose();
    final text = _icons.putIfAbsent(
      icon,
      () => TextPainter(
        text: TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: 18, color: selectionInk),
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
    embeds.removeListener(_dropScreen);
    _clearSelectionInk();
    _paperCache.dispose();
    _liveBands?.dispose();
    embeds.memory.leave(_backdrop);
    embeds.memory.leave(_floatingRuns);
    _screenAbove?.dispose();
    _screenAbove = null;
    _over?.dispose();
    _over = null;
    _dropPatch();
    _raised.dispose();
    _edges.clear();
    _ink.dispose();
    vello?.dispose();
    composer?.dispose();
    _outlineImage?.image.dispose();
    _outlineImage = null;
    for (final icon in _icons.values) {
      icon.dispose();
    }
    _frame = null;
    texts.dispose();
    screenUpload.dispose();
    _dragBackdrop.dispose();
    if (_ownsEmbeds) embeds.dispose();
    relieve();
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

ui.Rect _glowBox(core.Transform transform, ui.Path path) {
  final box = path.getBounds();
  if (box.isEmpty) return ui.Rect.zero;
  final core.Transform(:scale, :translateX, :translateY) = transform;
  final placed = ui.Rect.fromLTRB(box.left * scale + translateX, box.top * scale + translateY,
      box.right * scale + translateX, box.bottom * scale + translateY);
  const singlePrecision = 1 / (1 << 21);
  return placed.inflate((translateX.abs() + translateY.abs() + placed.longestSide) * singlePrecision);
}

ui.Rect _aroundBoth(ui.Rect a, ui.Rect b) => a.isEmpty ? b : b.isEmpty ? a : a.expandToInclude(b);

double _antialiasMargin(ui.Canvas canvas) {
  final m = canvas.getTransform();
  return 2 / math.min(math.sqrt(m[0] * m[0] + m[1] * m[1]), math.sqrt(m[4] * m[4] + m[5] * m[5]));
}

void paintGlow(ui.Canvas canvas, List<Glow> glow) {
  final darkened = <ui.Color, (int, ui.Rect)>{};
  var preserveOrder = false;
  for (final (transform, paths) in glow) {
    for (final (path, paint) in paths) {
      if (paint.blendMode == ui.BlendMode.srcOver && darkened.isNotEmpty) preserveOrder = true;
      if (paint.blendMode != ui.BlendMode.darken) continue;
      final box = _glowBox(transform, path);
      darkened.update(paint.color, (kept) => (kept.$1 + 1, _aroundBoth(kept.$2, box)), ifAbsent: () => (1, box));
    }
  }
  darkened.removeWhere((_, marks) => preserveOrder || marks.$1 == 1 || marks.$2.isEmpty);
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
  if (darkened.isEmpty) return;
  final margin = _antialiasMargin(canvas);
  for (final MapEntry(key: color, value: (_, box)) in darkened.entries) {
    final flat = ui.Paint()..color = color;
    canvas.saveLayer(box.inflate(margin), ui.Paint()..blendMode = ui.BlendMode.darken);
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
    this.onPainted,
    this.onGoToEmbed,
    this.textDirection,
    this.textOf,
  });

  final FrameOut frame;
  final FramePresenter presenter;
  final String? Function(EmbedFrame embed)? textOf;
  final ui.Picture? recording;
  final FrameOut? presentedFrame;
  final void Function(Object)? onPainted;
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
              image: !embed.text && !embed.page && !embed.mindMap,
              label: embed.text || embed.page ? textOf?.call(embed) : '${item.kind.title}, ${item.name}, pinned, $place',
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
      if (presentedFrame case final shown?) onPainted?.call(shown);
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
      return embed.id == old.id && embed.name == old.name && embed.textStamp == old.textStamp && embed.mapRevision == old.mapRevision &&
          embed.selected == old.selected && embed.pictureRect == old.pictureRect;
    });
  }
}

extension ScreenExport on FlutterPresenter {
  FlutterPresenter createExportPresenter({EmbedImages? decoded}) {
    final copy = FlutterPresenter(embeds: decoded)
      ..viewport = viewport
      ..overlap = overlap
      ..pixelRatio = pixelRatio
      ..deskColor = deskColor
      ..pageWidthMm = pageWidthMm
      ..pageHeightMm = pageHeightMm
      ..assets = assets;
    if (decoded == null) copy.embeds.copyMapsFrom(embeds);
    _ink.copyTo(copy._ink);
    return copy;
  }

  void paintExportScreen(ui.Canvas canvas, FrameOut frame, {double pixelRatio = 2, bool selectionChrome = false}) {
    _alive();
    if (!embeds.prepareMaps(frame, null, pixelRatio: pixelRatio)) throw StateError('Missing map snapshot');
    final outputPixels = (viewport.width * pixelRatio).ceil() * (viewport.height * pixelRatio).ceil();
    final maxPixels = math.max(1 << 21, outputPixels * 16);
    _paperCache.beginFrame();
    _exporting = true;
    try {
      final painted = _paintSyncScreen(canvas, frame, pixelRatio, true, committed: _tilesOf(frame), live: _ink.liveOf(frame),
          keepUpload: false, selectionChrome: selectionChrome, maxPixels: maxPixels, maxRuns: 1 << 22);
      if (!painted) throw StateError('Could not paint the exact screen export');
    } finally {
      _exporting = false;
    }
  }
}
