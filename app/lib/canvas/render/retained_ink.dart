import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, mapEquals;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core;
import '../../src/rust/stroke.dart';
import 'paper_painter.dart' show isDarkPaper;
import 'vello_texture.dart' show DirectVelloTiles;
import 'vello_tiles.dart';

typedef _Generation = ({BigInt generation, bool darkPaper, HighlighterOverlap overlap});
typedef PlacedInk = List<(core.Transform, TileInk)>;

typedef SheetInk = ({ui.Rect? page, bool dark, PlacedInk inks});

typedef LiveInk = ({ui.Rect? page, bool dark, core.VisibleTile tile, TileInk ink});

ui.Rect pageRect(PageFrameOut page) {
  final [left, top, right, bottom] = page.rectScreen;
  return ui.Rect.fromLTRB(left, top, right, bottom);
}

bool selectionDark(FrameOut frame) {
  final color = frame.spaceKind == SpaceKind.infinite ? frame.infinitePaper?.paperColor : frame.selection?.paperColor;
  return color != null && isDarkPaper(color);
}

extension SelectionPlacement on SelectionOut {
  bool get hasFloatingInk => pivot.isNotEmpty && hasInk;
  bool get hasPlacement => pivot.length == 2 && moved.length == 2;
  double get originX => pivot[0] + moved[0];
  double get originY => pivot[1] + moved[1];
  InkPose get geometryPose => geometryAt(originX, originY, angle, scale);
}

VelloFloating _floatingOf(SelectionOut selection, List<core.VisibleTile> pieces) {
  final SelectionOut(:bounds, scale: k) = selection;
  final at = ui.Offset(selection.originX, selection.originY);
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

class RetainedInk {
  RetainedInk(this.vello, this.onRetainedAcks) {
    if (onRetainedAcks != null) vello?.onRetainedLost = _onVelloRetainedLost;
  }

  final VelloTiles? vello;
  bool _disposed = false;
  final void Function(List<RetainedTileAck>)? onRetainedAcks;
  final Map<BigInt, TileInk> _tiles = {};
  final _loose = Expando<TileInk>();
  final _beforeAdded = Expando<TileInk>();
  final _retained = <BigInt, _Generation>{};
  Map<BigInt, BigInt> _lastAcked = {};
  bool _retainedDirty = false;
  bool inkLost = false;
  int meshUpdates = 0;
  int liftedReused = 0;
  int clonedReused = 0;
  int lastChangedMeshTiles = 0;
  bool lastSelectionDropped = false;
  TileInk? _floatingMesh;
  final _lifted = <BigInt, ({TileInk ink, _Generation? retained})>{};
  List<core.VisibleTile>? _pieces;

  static final _noBounds = Float32List(4);
  static const identity = core.Transform(scale: 1, translateX: 0, translateY: 0);

  List<(List<core.VisibleTile>, bool, ui.Rect?)> _sheets = [];
  List<core.VisibleTile>? _lastPieces;
  List<core.VisibleTile> _committed = const [];
  List<PageGlow> _glow = const [];
  VelloStyle? _style;
  InkPages _places = noPages;
  bool _floatingDark = false;

  HighlighterOverlap _overlap = HighlighterOverlap.blend;

  HighlighterOverlap get overlap => _overlap;

  set overlap(HighlighterOverlap value) {
    if (_overlap == value) return;
    _overlap = value;
    _retainedDirty = true;
    _syncRetainedAcks();
  }

  TileInk? operator [](BigInt id) => _tiles[id];
  TileInk? before(Mesh mesh) => _beforeAdded[mesh];
  int get generationCount => _retained.length;
  int get count => _tiles.length;
  bool get hasFloating => _floatingMesh != null || _pieces != null;

  void copyTo(RetainedInk copy) {
    copy._tiles.addAll(_tiles);
    copy._retained.addAll(_retained);
    copy._floatingMesh = _floatingMesh;
    copy._pieces = _pieces;
    copy._lifted.addAll(_lifted);
  }

  void dispose() {
    _disposed = true;
    vello?.onRetainedLost = null;
    _dropFloating();
    _tiles.clear();
    _retained.clear();
    _lastAcked.clear();
    onRetainedAcks?.call(const []);
  }

  void _updateTiles(List<core.VisibleTile> tiles, {required bool darkPaper}) {
    for (final tile in tiles) {
      final mesh = tile.changedMesh;
      if (mesh == null) {
        final sourceId = tile.clonedFrom;
        final generation = tile.contentGeneration;
        if (sourceId != null &&
            generation != null &&
            onRetainedAcks != null &&
            _retained[tile.id]?.generation != generation) {
          final source = _tiles[sourceId] ?? _lifted[sourceId]?.ink;
          final sourceMeta = _retained[sourceId] ?? _lifted[sourceId]?.retained;
          if (source != null &&
              sourceMeta != null &&
              sourceMeta.overlap == overlap &&
              sourceMeta.darkPaper == darkPaper) {
            _tiles[tile.id] = source;
            _retained[tile.id] = (generation: generation, darkPaper: darkPaper, overlap: overlap);
            _retainedDirty = true;
            clonedReused++;
          }
        }
        if (generation != null && _retained[tile.id]?.generation != generation) {
          _tiles.remove(tile.id);
          if (_retained.remove(tile.id) != null) _retainedDirty = true;
        }
        continue;
      }
      if (tile.addedMesh case final added? when tile.addedAfter != 0) _beforeAdded[added] = _tiles[tile.id];
      _tiles[tile.id] = TileInk(mesh, tile.changedStyles, box: _ownBox(tile));
      meshUpdates++;
      lastChangedMeshTiles++;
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
        _tiles[tile.id] = saved.ink;
        _retained[tile.id] = meta!;
        _retainedDirty = true;
        liftedReused++;
      }
    }

    if (frame.spaceKind == SpaceKind.infinite) {
      restoreFrom(frame.tiles, selectionDark(frame));
    } else {
      for (final page in frame.pages) {
        restoreFrom(page.tiles, isDarkPaper(page.paper.paperColor));
      }
    }
  }

  void _onVelloRetainedLost() {
    if (_disposed) return;
    inkLost = true;
    _retainedDirty = true;
    _syncRetainedAcks();
  }

  void _syncRetainedAcks() {
    final cb = onRetainedAcks;
    if (cb == null || !_retainedDirty) return;
    _retainedDirty = false;
    final current = <BigInt, BigInt>{};
    void check(BigInt id, _Generation? meta, TileInk? ink, {bool lifted = false}) {
      if (meta == null || meta.overlap != overlap) return;
      if (ink?.inkFor(overlap, meta.darkPaper) != null ||
          (vello?.hasRetainedGeneration(id, meta.generation, overlap: overlap, darkPaper: meta.darkPaper) ?? lifted)) {
        current[id] = meta.generation;
      }
    }
    for (final MapEntry(:key, :value) in _retained.entries) {
      check(key, value, _tiles[key]);
    }
    for (final MapEntry(:key, :value) in _lifted.entries) {
      check(key, value.retained, value.ink, lifted: true);
    }
    if (mapEquals(current, _lastAcked)) return;
    _lastAcked = current;
    cb([for (final entry in current.entries) RetainedTileAck(id: entry.key, generation: entry.value)]);
  }

  void _updateVello(VelloTiles vello, FrameOut frame, bool same, double pixelRatio) {
    if (!same) {
      _places = (
        rects: [for (final page in frame.pages) pageRect(page)],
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
            else if (_tiles[tile.id] case final ink?
                when !vello.hasRetainedInk(tile.id, overlap: overlap, darkPaper: dark.contains(tile.id)))
              core.VisibleTile(
                id: tile.id,
                transform: tile.transform,
                changedMesh: ink.mesh,
                changedStyles: ink.styles,
                bounds: tile.bounds,
                contentGeneration: tile.contentGeneration,
                clonedFrom: tile.clonedFrom,
              )
            else if (_tiles.containsKey(tile.id))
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
    final live = liveOf(frame);
    final stroke = live?.tile;
    final darkStroke = live?.dark == true;
    if (vello is DirectVelloTiles) {
      vello.changed = frame.changed;
      vello.update(_committed, pixelRatio, style: _style!, stroke: stroke, darkStroke: darkStroke,
          selected: frame.selection != null, presentationEpoch: frame.presentationEpoch,
          transformedGrab: _transformedGrab(frame));
      return;
    }
    final style = darkStroke
        ? VelloStyle(overlap: overlap, darkPaper: {..._style!.darkPaper, VelloTiles.liveId})
        : _style!;
    vello.update(stroke == null ? _committed : [..._committed, stroke], pixelRatio, style: style);
  }

  bool _transformedGrab(FrameOut frame) {
    final selection = frame.selection;
    if (selection == null || selection.mesh == null && selection.lifted == null || selection.moved.length != 2) {
      return false;
    }
    final [dx, dy] = selection.moved;
    final stretch = selection.stretch;
    if (dx == 0 && dy == 0 && selection.angle == 0 && selection.scale == 1 &&
        (stretch == null || stretch.x == 1 && stretch.y == 1)) {
      return false;
    }
    if (selection.bounds case [final l, final t, final r, final b] when frame.pages.isNotEmpty) {
      final source = ui.Rect.fromLTRB(l - dx, t - dy, r - dx, b - dy);
      for (final page in frame.pages) {
        if (!page.hasOverflow) continue;
        final rect = pageRect(page);
        if (rect.overlaps(source) && rect.intersect(source) != source) return false;
      }
    }
    return true;
  }

  void update(FrameOut frame, double pixelRatio) {
    final lost = inkLost;
    inkLost = false;
    final clean = lastChangedMeshTiles == 0;
    lastChangedMeshTiles = 0;
    final selection = frame.selection;
    lastSelectionDropped = selection == null || selection.pivot.isEmpty;
    if (selection == null || !selection.hasFloatingInk) {
      _restoreRetainedLifted(frame);
      _dropFloating();
    } else if (selection.mesh case final mesh?) {
      _dropFloating();
      final content = TileInk(mesh, selection.styles);
      _floatingMesh = content;
      _pieces = [
        for (final (i, (piece, styles)) in VelloInk.split(mesh, selection.styles).indexed)
          core.VisibleTile(
            id: VelloTiles.floatingId - BigInt.from(i),
            transform: identity,
            changedMesh: piece,
            changedStyles: styles,
            bounds: _noBounds,
          ),
      ];
    } else if (selection.lifted case final lifted?) {
      _lift(lifted, selection.pivot);
    }
    final floatingDark = selectionDark(frame);
    final sheets = [
      if (frame.spaceKind == SpaceKind.infinite) (frame.tiles, floatingDark, null),
      for (final page in frame.pages) (page.tiles, isDarkPaper(page.paper.paperColor), pageRect(page)),
    ];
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
    if (vello case final vello?) {
      final pieces = _pieces;
      if (selection != null && selection.hasInk && selection.bounds.length == 4) vello.prepareFloating();
      vello.floating = pieces == null || selection == null || !selection.hasPlacement
          ? null
          : _floatingOf(selection, pieces);
      _updateVello(vello, frame, same, pixelRatio);
      if (pieces != null && pieces.any((piece) => piece.changedMesh != null)) {
        _pieces = [
          for (final piece in pieces)
            core.VisibleTile(id: piece.id, transform: piece.transform, bounds: piece.bounds, contentGeneration: piece.contentGeneration),
        ];
      }
    }
    for (final (tiles, dark, _) in changed) {
      _updateTiles(tiles, darkPaper: dark);
    }
    if (!same && vello != null) {
      _glow = [for (final sheet in sheetsOf(frame)) (sheet.page, _glowOf(sheet.inks, sheet.dark))];
    }
    vello?.glow = _glow;
    if (!same && (frame.pages.isNotEmpty || _tiles.length != frame.tiles.length ||
        !frame.tiles.every((tile) => _tiles.containsKey(tile.id)))) {
      final visible = <BigInt>{for (final (tiles, _, _) in sheets) for (final tile in tiles) tile.id};
      _tiles.removeWhere((id, _) {
        if (visible.contains(id)) return false;
        if (_retained.remove(id) != null) _retainedDirty = true;
        return true;
      });
    }
    _syncRetainedAcks();
  }

  List<Glow> floatingGlow(bool dark) {
    final glow = <Glow>[];
    visitFloating((t, ink) {
      if (ink?.highlightersFor(overlap, dark) case final paths? when paths.isNotEmpty) {
        glow.add((t ?? identity, paths));
      }
    });
    return glow;
  }

  TileInk looseInk(Mesh mesh, List<core.StyleRun>? styles) => switch (_loose[mesh]) {
    final kept? when listEquals(kept.styles, styles) => kept,
    _ => _loose[mesh] = TileInk(mesh, styles),
  };

  TileInk activeInk(Mesh mesh, core.StyleRun? style, core.StyleRun? fill) =>
      looseInk(mesh, style == null && fill == null ? null : [?fill, ?style]);

  LiveInk? liveOf(FrameOut frame) {
    LiveInk? live(ui.Rect? page, bool dark, Mesh mesh, core.StyleRun? style, core.StyleRun? fill, core.Transform? at) {
      final transform = activeInkTransform(mesh, at);
      if (transform == null) return null;
      final ink = activeInk(mesh, style, fill);
      final tile = core.VisibleTile(id: VelloTiles.liveId, transform: transform, bounds: _noBounds,
          changedMesh: mesh, changedStyles: ink.styles);
      return (page: page, dark: dark, tile: tile, ink: ink);
    }
    if (frame.spaceKind == SpaceKind.infinite) {
      return live(null, selectionDark(frame), frame.activeMesh, frame.activeStyle, frame.activeFill, frame.activeTransform);
    }
    for (final page in frame.pages) {
      if (page.activeTransform == null) continue;
      return live(pageRect(page), isDarkPaper(page.paper.paperColor), page.activeMesh, page.activeStyle, page.activeFill, page.activeTransform);
    }
    return null;
  }

  List<SheetInk> sheetsOf(FrameOut frame, {List<core.VisibleTile>? added}) {
    PlacedInk inks(List<core.VisibleTile> tiles) => added == null
        ? [
            for (final tile in tiles)
              if (_tiles[tile.id] case final ink?) (tile.transform, ink),
          ]
        : [
            for (final piece in added)
              if (frame.spaceKind == SpaceKind.infinite || tiles.any((tile) => tile.id == piece.id))
                (piece.transform, looseInk(piece.addedMesh!, piece.addedStyles)),
          ];
    return frame.spaceKind == SpaceKind.infinite
        ? [(page: null, dark: selectionDark(frame), inks: inks(frame.tiles))]
        : [
            for (final page in frame.pages)
              (page: pageRect(page), dark: isDarkPaper(page.paper.paperColor), inks: inks(page.tiles)),
          ];
  }

  static ui.Rect? _ownBox(core.VisibleTile tile) {
    final core.VisibleTile(:bounds, transform: core.Transform(:scale, :translateX, :translateY)) = tile;
    if (bounds.length != 4 || bounds[2] <= bounds[0] || bounds[3] <= bounds[1]) return null;
    return ui.Rect.fromLTRB((bounds[0] - translateX) / scale, (bounds[1] - translateY) / scale,
        (bounds[2] - translateX) / scale, (bounds[3] - translateY) / scale);
  }

  List<Glow> _glowOf(Iterable<(core.Transform, TileInk)> inks, bool dark) => [
    for (final (transform, ink) in inks)
      if (ink.highlightersFor(overlap, dark) case final paths when paths.isNotEmpty) (transform, paths),
  ];

  void _lift(List<core.VisibleTile> tiles, Float32List pivot) {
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
      final ink = _tiles.remove(tile.id);
      final retained = _retained.remove(tile.id);
      if (retained != null) _retainedDirty = true;
      if (ink == null) continue;
      _lifted[tile.id] = (ink: ink, retained: retained);
    }
  }

  void _dropFloating() {
    _pieces = null;
    _floatingMesh = null;
    if (_lifted.isNotEmpty) _retainedDirty = true;
    _lifted.clear();
  }

  void visitFloating(void Function(core.Transform?, TileInk?) draw) {
    if (_floatingMesh case final mesh?) {
      draw(null, mesh);
    } else if (_pieces case final pieces?) {
      for (final piece in pieces) {
        draw(piece.transform, _lifted[piece.id]?.ink);
      }
    }
  }
}

class TileInk {
  TileInk(this.mesh, this.styles, {ui.Rect? box}) : _knownBox = box;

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
    if (styles?.any((run) => run.isHighlighter || run.color >>> 24 != 0xff) != true) return const [];
    final ink = inkFor(overlap, darkPaper);
    if (ink == null) return const [];
    final kept = _highlighters;
    if (kept != null && identical(kept.$1, ink)) return kept.$2;
    final paths = ink.highlighterPaths();
    _highlighters = (ink, paths);
    return paths;
  }
}
