import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show ChangedInk, EmbedFrame, FrameOut, InkMark;
import '../../src/rust/scene.dart' show Transform, VisibleTile;
import '../../theme/brand.dart' show BrandTokens;
import 'pinned_card.dart';
import 'vello_tiles.dart' show VelloInk;

typedef RaisedTileInk = ({
  Object token,
  ui.Rect box,
  VelloInk? Function(HighlighterOverlap overlap, bool darkPaper) inkFor,
});

typedef _Moved = ({double scale, double x, double y});
typedef _LaterInk = List<(BigInt, Object, Transform)>;

sealed class _PatchItem {
  _PatchItem(this.inkFrom, this.bounds);

  final int inkFrom;
  ui.Rect bounds;
}

class _SolidItem extends _PatchItem {
  _SolidItem(this.embed, int inkFrom, this.box, {required this.live}) : super(inkFrom, box);

  final EmbedFrame embed;
  final ui.Rect box;
  final bool live;
}

class _GroupItem extends _PatchItem {
  _GroupItem(this.cards, this.boxes, ui.Rect bounds, int inkFrom) : super(inkFrom, bounds);

  final List<EmbedFrame> cards;
  final List<ui.Rect> boxes;
}

class _InkRecording {
  _InkRecording({
    required this.picture,
    required this.hasInk,
    required this.mark,
    required this.presentationEpoch,
    required this.darkPaper,
    required this.overlap,
    required this.recordedArea,
    required this.cardBoxes,
    required this.laterInk,
    required this.includedTokens,
    required this.pendingChanged,
  });

  final ui.Picture picture;
  final bool hasInk;
  final InkMark? mark;
  final BigInt? presentationEpoch;
  final bool darkPaper;
  final HighlighterOverlap overlap;
  ui.Rect recordedArea;
  final List<ui.Rect> cardBoxes;
  _LaterInk laterInk;
  final Map<BigInt, Object> includedTokens;
  bool pendingChanged;
}

class RaisedCards {
  static const maxGroups = 8;
  static const maxRepaintedOutlines = 2000;
  static const maxRepaintedShare = 1 / 8;

  static const _Moved _unmoved = (scale: 1.0, x: 0.0, y: 0.0);
  static final _plainPaint = ui.Paint();
  static final _solidPaint = ui.Paint()
    ..colorFilter = const ui.ColorFilter.matrix([
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 0, 255,
    ]);
  static final _cutPaint = ui.Paint()..blendMode = ui.BlendMode.dstIn;

  final Map<Object, _InkRecording> _cache = {};
  final Set<Object> _usedKeys = {};
  int _lastGroups = 0;
  int _recordings = 0;
  ChangedInk? _frameChanged;
  InkMark? _frameMark;
  BigInt? _presentationEpoch;
  int? _viewRevision;
  int? _lastViewRevision;
  bool _coversTexture = false;
  bool _textureMoved = false;
  bool _hasAddedInk = false;

  int get lastGroups => _lastGroups;
  int get recordings => _recordings;

  static bool hasRaisedIn(List<EmbedFrame> embeds) => embeds.any((embed) => embed.inkFrom != null);

  static bool hasRaised(FrameOut frame) =>
      hasRaisedIn(frame.pinnedEmbeds) || frame.pages.any((page) => hasRaisedIn(page.pinnedEmbeds));

  void beginFrame(
    FrameOut frame, {
    required bool coversTexture,
    required bool textureMoved,
    required bool hasAddedInk,
  }) {
    _lastGroups = 0;
    _usedKeys.clear();
    _frameChanged = frame.changed;
    _frameMark = frame.mark;
    _presentationEpoch = frame.presentationEpoch;
    _lastViewRevision = _viewRevision;
    _viewRevision = frame.viewRevision;
    _coversTexture = coversTexture;
    _textureMoved = textureMoved;
    _hasAddedInk = hasAddedInk;
    if (!hasRaised(frame) && _cache.isNotEmpty) {
      clear();
    }
  }

  void pruneUnused() {
    if (_cache.isNotEmpty) {
      _cache.removeWhere((key, entry) {
        if (_usedKeys.contains(key)) return false;
        entry.picture.dispose();
        return true;
      });
    }
  }

  void clear() {
    for (final entry in _cache.values) {
      entry.picture.dispose();
    }
    _cache.clear();
  }

  void dispose() => clear();

  void paintSheet(
    ui.Canvas canvas, {
    required BrandTokens theme,
    required int pageId,
    required List<EmbedFrame> embeds,
    required List<VisibleTile> tiles,
    required Set<int> livePages,
    required ui.Size viewport,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required bool roundEmbeds,
    required bool shadows,
    required bool countGroups,
    required ui.Rect? clipTo,
    required double pixelRatio,
    required void Function(ui.Canvas canvas)? paintPaper,
    required RaisedTileInk? Function(BigInt id) inkOf,
    required void Function(ui.Canvas canvas, EmbedFrame embed, {required bool shadows}) paintCard,
    required void Function(ui.Canvas canvas, List<EmbedFrame> frames) paintTexts,
  }) {
    final items = _buildItems(
      embeds,
      tiles,
      livePages: livePages,
      viewport: viewport,
      darkPaper: darkPaper,
      overlap: overlap,
      inkOf: inkOf,
    );
    if (items.isEmpty) return;

    var groupIndex = 0;
    for (final (i, item) in items.indexed) {
      canvas.save();
      clipOutCards(canvas, [
        for (final later in items.skip(i + 1))
          if (later case _SolidItem(live: true, :final embed)) embed.card,
      ], viewport);
      switch (item) {
        case _SolidItem():
          final key = (pageId, item.embed.id);
          _usedKeys.add(key);
          final (recording, moved) = _ensureRecording(
            key,
            inkFrom: item.inkFrom,
            itemBounds: item.bounds,
            cardBoxes: [item.box],
            multiCard: false,
            tiles: tiles,
            viewport: viewport,
            darkPaper: darkPaper,
            overlap: overlap,
            inkOf: inkOf,
          );
          if (!item.live) paintCard(canvas, item.embed, shadows: shadows);
          if (recording.hasInk) {
            canvas.save();
            if (roundEmbeds) {
              canvas.clipRRect(item.embed.card);
            } else {
              canvas.clipRect(item.box);
            }
            _drawRecordedInk(canvas, recording, moved);
            canvas.restore();
          }
        case _GroupItem():
          final key = (pageId, ('g', groupIndex++));
          _usedKeys.add(key);
          final (recording, moved) = _ensureRecording(
            key,
            inkFrom: item.inkFrom,
            itemBounds: item.bounds,
            cardBoxes: item.boxes,
            multiCard: item.cards.length > 1,
            tiles: tiles,
            viewport: viewport,
            darkPaper: darkPaper,
            overlap: overlap,
            inkOf: inkOf,
          );
          if (!recording.hasInk) {
            _paintGroupCards(canvas, item.cards, shadows: shadows, paintCard: paintCard, paintTexts: paintTexts);
            canvas.restore();
            continue;
          }
          if (countGroups) _lastGroups++;
          if (roundEmbeds && shadows) {
            for (final card in item.cards) {
              if (!card.text && !card.mindMap) paintCardShadow(canvas, card.card, viewport, theme);
            }
          }
          var layerBounds = item.bounds.inflate(1);
          if (!viewport.isEmpty) layerBounds = layerBounds.intersect(ui.Offset.zero & viewport);
          if (clipTo != null) layerBounds = layerBounds.intersect(clipTo);
          if (layerBounds.isEmpty || !layerBounds.isFinite) {
            canvas.restore();
            continue;
          }
          final snapped = ui.Rect.fromLTRB(
            layerBounds.left.floorToDouble(),
            layerBounds.top.floorToDouble(),
            layerBounds.right.ceilToDouble(),
            layerBounds.bottom.ceilToDouble(),
          );
          final recorder = ui.PictureRecorder();
          _paintGroupCards(ui.Canvas(recorder), item.cards, shadows: false, paintCard: paintCard, paintTexts: paintTexts);
          final cardsPicture = recorder.endRecording();
          canvas.saveLayer(snapped, _plainPaint);
          canvas.saveLayer(snapped, _solidPaint);
          canvas.drawPicture(cardsPicture);
          canvas.restore();
          _drawRecordedInk(canvas, recording, moved);
          canvas.saveLayer(snapped, _cutPaint);
          canvas.drawPicture(cardsPicture);
          canvas.restore();
          canvas.restore();
          cardsPicture.dispose();
      }
      canvas.restore();
    }
    if (paintPaper == null || darkPaper || overlap != HighlighterOverlap.blend) return;
    final shown = clipTo == null ? ui.Offset.zero & viewport : clipTo.intersect(ui.Offset.zero & viewport);
    final parts = _partsToRepaint(
      embeds,
      tiles,
      livePages: livePages,
      viewport: viewport,
      shown: shown,
      pixelRatio: pixelRatio,
      inkOf: inkOf,
    );
    for (final (id, part) in parts) {
      canvas
        ..save()
        ..clipRect(part, doAntiAlias: false);
      clipOutCards(canvas, [
        for (final embed in embeds)
          if (livePages.contains(embed.id)) embed.card,
      ], viewport);
      paintPaper(canvas);
      var next = 0;
      void inkUpTo(int end) {
        if (end <= next) return;
        final key = (pageId, ('p', id, next));
        _usedKeys.add(key);
        final (recording, moved) = _ensureRecording(
          key,
          inkFrom: next,
          itemBounds: part,
          cardBoxes: [part],
          multiCard: false,
          tiles: end == tiles.length ? tiles : tiles.sublist(0, end),
          viewport: viewport,
          darkPaper: darkPaper,
          overlap: overlap,
          inkOf: inkOf,
        );
        if (recording.hasInk) _drawRecordedInk(canvas, recording, moved);
        next = end;
      }

      final reach = part.inflate(cardShadowReach);
      for (final embed in embeds) {
        if (livePages.contains(embed.id) || !embed.card.outerRect.overlaps(reach)) continue;
        if (embed.inkFrom case final from?) inkUpTo(math.min(from, tiles.length));
        if (embed.text) {
          paintTexts(canvas, [embed]);
        } else {
          paintCard(canvas, embed, shadows: shadows);
        }
      }
      inkUpTo(tiles.length);
      canvas.restore();
    }
  }

  static List<(int, ui.Rect)> _partsToRepaint(
    List<EmbedFrame> embeds,
    List<VisibleTile> tiles, {
    required Set<int> livePages,
    required ui.Size viewport,
    required ui.Rect shown,
    required double pixelRatio,
    required RaisedTileInk? Function(BigInt id) inkOf,
  }) {
    final parts = <(int, ui.Rect)>[];
    var area = 0.0;
    var outlines = 0;
    for (final embed in embeds) {
      final from = embed.inkFrom;
      if (from == null || !embed.seeThrough || embed.text || livePages.contains(embed.id)) continue;
      final card = embed.card.outerRect.intersect(shown);
      if (card.isEmpty || !card.isFinite) continue;
      ui.Rect? marked;
      for (var i = from; i < tiles.length; i++) {
        _visitContours(tiles[i], card, inkOf, highlighters: true, (box) {
          marked = marked?.expandToInclude(box) ?? box;
        });
      }
      if (marked == null) continue;
      final met = card.intersect(marked!);
      final part = ui.Rect.fromLTRB(
        (met.left * pixelRatio).floor() / pixelRatio,
        (met.top * pixelRatio).floor() / pixelRatio,
        (met.right * pixelRatio).ceil() / pixelRatio,
        (met.bottom * pixelRatio).ceil() / pixelRatio,
      );
      area += part.width * part.height;
      if (area > viewport.width * viewport.height * maxRepaintedShare) return const [];
      for (final tile in tiles) {
        _visitContours(tile, part, inkOf, (_) => outlines++);
        if (outlines > maxRepaintedOutlines) return const [];
      }
      parts.add((embed.id, part));
    }
    return parts;
  }

  static void _visitContours(
    VisibleTile tile,
    ui.Rect area,
    RaisedTileInk? Function(BigInt id) inkOf,
    void Function(ui.Rect box) visit, {
    bool highlighters = false,
  }) {
    final tileInk = inkOf(tile.id);
    if (tileInk == null || tileInk.box.isEmpty || !_placedBox(tile.transform, tileInk.box).overlaps(area)) return;
    final ink = tileInk.inkFor(HighlighterOverlap.blend, false);
    if (ink == null) return;
    for (final layer in ink.layers) {
      if (highlighters && layer.blend != ui.BlendMode.darken) continue;
      for (var c = layer.contourStart; c < layer.contourEnd; c++) {
        final box = _placedBox(
          tile.transform,
          ui.Rect.fromLTRB(
            ink.contourBounds[c * 4],
            ink.contourBounds[c * 4 + 1],
            ink.contourBounds[c * 4 + 2],
            ink.contourBounds[c * 4 + 3],
          ),
        );
        if (box.overlaps(area)) visit(box);
      }
    }
  }

  void _paintGroupCards(
    ui.Canvas canvas,
    List<EmbedFrame> cards, {
    required bool shadows,
    required void Function(ui.Canvas canvas, EmbedFrame embed, {required bool shadows}) paintCard,
    required void Function(ui.Canvas canvas, List<EmbedFrame> frames) paintTexts,
  }) {
    var i = 0;
    while (i < cards.length) {
      if (cards[i].text) {
        final start = i;
        while (i < cards.length && cards[i].text) {
          i++;
        }
        paintTexts(canvas, cards.sublist(start, i));
      } else {
        paintCard(canvas, cards[i], shadows: shadows);
        i++;
      }
    }
  }

  List<_PatchItem> _buildItems(
    List<EmbedFrame> embeds,
    List<VisibleTile> tiles, {
    required Set<int> livePages,
    required ui.Size viewport,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required RaisedTileInk? Function(BigInt id) inkOf,
  }) {
    final items = <_PatchItem>[];
    var groupCount = 0;

    for (final embed in embeds) {
      final rawFrom = embed.inkFrom;
      if (rawFrom == null) continue;
      final from = rawFrom.clamp(0, tiles.length);
      final box = embed.card.outerRect;
      final live = livePages.contains(embed.id);
      if (live || !embed.seeThrough) {
        items.add(_SolidItem(embed, from, box, live: live));
        continue;
      }

      var lastGroupAt = -1;
      for (var i = items.length - 1; i >= 0; i--) {
        if (items[i] is _GroupItem) {
          lastGroupAt = i;
          break;
        }
      }

      var joined = false;
      if (lastGroupAt != -1) {
        final group = items[lastGroupAt] as _GroupItem;
        var blocked = false;
        for (var i = lastGroupAt + 1; i < items.length; i++) {
          final solid = items[i] as _SolidItem;
          if (solid.box.overlaps(group.bounds) || solid.box.overlaps(box)) {
            blocked = true;
            break;
          }
        }
        if (!blocked && group.inkFrom < from) {
          for (var t = group.inkFrom; t < from; t++) {
            final tile = tiles[t];
            if (tileTouchesBoxes(tile, group.bounds, group.boxes, darkPaper, overlap, inkOf) ||
                tileTouchesBoxes(tile, box, [box], darkPaper, overlap, inkOf)) {
              blocked = true;
              break;
            }
          }
        }
        if (!blocked) {
          group.cards.add(embed);
          group.boxes.add(box);
          group.bounds = group.bounds.expandToInclude(box);
          joined = true;
        }
      }

      if (!joined) {
        items.add(_GroupItem([embed], [box], box, from));
        groupCount++;
      }
    }

    while (groupCount > maxGroups) {
      var firstAt = -1;
      var secondAt = -1;
      for (var i = 0; i < items.length; i++) {
        if (items[i] is _GroupItem) {
          if (firstAt == -1) {
            firstAt = i;
          } else {
            secondAt = i;
            break;
          }
        }
      }
      if (secondAt == -1) break;
      final first = items[firstAt] as _GroupItem;
      final second = items[secondAt] as _GroupItem;
      second.cards.insertAll(0, first.cards);
      second.boxes.insertAll(0, first.boxes);
      second.bounds = second.bounds.expandToInclude(first.bounds);
      items.removeAt(firstAt);
      groupCount--;
    }

    return items;
  }

  (_InkRecording, _Moved) _ensureRecording(
    Object key, {
    required int inkFrom,
    required ui.Rect itemBounds,
    required List<ui.Rect> cardBoxes,
    required bool multiCard,
    required List<VisibleTile> tiles,
    required ui.Size viewport,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required RaisedTileInk? Function(BigInt id) inkOf,
  }) {
    final cached = _cache[key];
    if (cached != null) {
      final moved = _moved(cached.mark, _frameMark);
      if (moved != null &&
          _canReuse(cached, moved, inkFrom: inkFrom, itemBounds: itemBounds, cardBoxes: cardBoxes, tiles: tiles, inkOf: inkOf, darkPaper: darkPaper, overlap: overlap)) {
        return (cached, moved);
      }
      cached.picture.dispose();
    }

    final pad = multiCard && !viewport.isEmpty ? viewport.longestSide * 0.25 : 1.0;
    final recordedArea = itemBounds.inflate(pad);
    final recording = _recordLaterInk(
      tiles.sublist(inkFrom),
      itemBounds: itemBounds,
      cardBoxes: cardBoxes,
      recordedArea: recordedArea,
      darkPaper: darkPaper,
      overlap: overlap,
      inkOf: inkOf,
    );
    _cache[key] = recording;
    return (recording, _unmoved);
  }

  bool _canReuse(
    _InkRecording cached,
    _Moved moved, {
    required int inkFrom,
    required ui.Rect itemBounds,
    required List<ui.Rect> cardBoxes,
    required List<VisibleTile> tiles,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required RaisedTileInk? Function(BigInt id) inkOf,
  }) {
    if (cached.presentationEpoch != _presentationEpoch ||
        cached.darkPaper != darkPaper ||
        cached.overlap != overlap) {
      return false;
    }
    if ((moved.scale - 1.0).abs() > 1e-3 && !_textureMoved && _viewRevision == _lastViewRevision) {
      return false;
    }
    final r = cached.recordedArea;
    final covered = ui.Rect.fromLTRB(
      r.left * moved.scale + moved.x,
      r.top * moved.scale + moved.y,
      r.right * moved.scale + moved.x,
      r.bottom * moved.scale + moved.y,
    );
    if (!covered.isFinite ||
        itemBounds.left < covered.left - 0.5 ||
        itemBounds.top < covered.top - 0.5 ||
        itemBounds.right > covered.right + 0.5 ||
        itemBounds.bottom > covered.bottom + 0.5) {
      return false;
    }

    final laterIds = <BigInt>{};
    for (var i = inkFrom; i < tiles.length; i++) {
      laterIds.add(tiles[i].id);
    }

    final frameChanged = _frameChanged;
    if (frameChanged != null) {
      final changedRect = ui.Rect.fromLTRB(frameChanged.left, frameChanged.top, frameChanged.right, frameChanged.bottom);
      if (!changedRect.isFinite || changedRect.inflate(2).overlaps(itemBounds)) {
        if (!_coversTexture || !frameChanged.onlyAdded) {
          return moved == _unmoved &&
              listEquals(cached.cardBoxes, cardBoxes) &&
              listEquals(cached.laterInk, _laterInkIn(cached.recordedArea, tiles.skip(inkFrom), inkOf));
        }
        for (var i = inkFrom; i < tiles.length; i++) {
          final tile = tiles[i];
          final ink = inkOf(tile.id);
          if (ink == null || ink.box.isEmpty) continue;
          final placed = _placedBox(tile.transform, ink.box);
          if (!placed.isFinite || placed.overlaps(itemBounds)) {
            if (!identical(ink.token, cached.includedTokens[tile.id])) return false;
          }
        }
        cached.pendingChanged = true;
      } else {
        final paddingChanged = changedRect.inflate(2).overlaps(covered);
        if (paddingChanged) {
          cached.recordedArea = ui.Rect.fromLTRB(
            (itemBounds.left - moved.x) / moved.scale,
            (itemBounds.top - moved.y) / moved.scale,
            (itemBounds.right - moved.x) / moved.scale,
            (itemBounds.bottom - moved.y) / moved.scale,
          );
        }
        cached.laterInk = _laterInkIn(paddingChanged ? itemBounds : covered, tiles.skip(inkFrom), inkOf);
        for (final id in cached.includedTokens.keys.toList()) {
          if (!laterIds.contains(id)) return false;
          final ink = inkOf(id);
          if (ink != null) cached.includedTokens[id] = ink.token;
        }
      }
    } else if (cached.pendingChanged && !_hasAddedInk) {
      return false;
    }

    for (final entry in cached.includedTokens.entries) {
      if (!laterIds.contains(entry.key)) return false;
      if (frameChanged == null && !identical(inkOf(entry.key)?.token, entry.value)) {
        return false;
      }
    }

    for (var i = inkFrom; i < tiles.length; i++) {
      final tile = tiles[i];
      if (cached.hasInk && cached.includedTokens.containsKey(tile.id)) continue;
      if (inkOf(tile.id) == null) continue;
      if (tileTouchesBoxes(tile, itemBounds, cardBoxes, darkPaper, overlap, inkOf)) {
        return false;
      }
    }
    return true;
  }

  _InkRecording _recordLaterInk(
    List<VisibleTile> laterTiles, {
    required ui.Rect itemBounds,
    required List<ui.Rect> cardBoxes,
    required ui.Rect recordedArea,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required RaisedTileInk? Function(BigInt id) inkOf,
  }) {
    _recordings++;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final includedTokens = <BigInt, Object>{};
    final hasInk = paintLaterInk(canvas, laterTiles, itemBounds: itemBounds, cardBoxes: cardBoxes,
        recordedArea: recordedArea, darkPaper: darkPaper, overlap: overlap, inkOf: inkOf, includedTokens: includedTokens);
    return _InkRecording(
      picture: recorder.endRecording(),
      hasInk: hasInk,
      mark: _frameMark,
      presentationEpoch: _presentationEpoch,
      darkPaper: darkPaper,
      overlap: overlap,
      recordedArea: recordedArea,
      cardBoxes: List.of(cardBoxes),
      laterInk: _laterInkIn(recordedArea, laterTiles, inkOf),
      includedTokens: includedTokens,
      pendingChanged: false,
    );
  }

  static _LaterInk _laterInkIn(ui.Rect area, Iterable<VisibleTile> laterTiles, RaisedTileInk? Function(BigInt id) inkOf) {
    final found = <(BigInt, Object, Transform)>[];
    for (final tile in laterTiles) {
      final ink = inkOf(tile.id);
      if (ink == null || ink.box.isEmpty) continue;
      final placed = _placedBox(tile.transform, ink.box);
      if (!placed.isFinite || placed.overlaps(area)) found.add((tile.id, ink.token, tile.transform));
    }
    return found;
  }

  static bool paintLaterInk(
    ui.Canvas canvas,
    List<VisibleTile> laterTiles, {
    required ui.Rect itemBounds,
    required List<ui.Rect> cardBoxes,
    required ui.Rect recordedArea,
    required bool darkPaper,
    required HighlighterOverlap overlap,
    required RaisedTileInk? Function(BigInt id) inkOf,
    Map<BigInt, Object>? includedTokens,
  }) {
    var hasInk = false;

    for (final tile in laterTiles) {
      final tileInk = inkOf(tile.id);
      if (tileInk == null || tileInk.box.isEmpty) continue;
      final placed = _placedBox(tile.transform, tileInk.box);
      if (placed.isFinite && !placed.overlaps(recordedArea)) continue;
      final velloInk = tileInk.inkFor(overlap, darkPaper);
      if (velloInk == null) continue;

      final t = tile.transform;
      final localArea = _toLocal(recordedArea, t);
      final localBounds = _toLocal(itemBounds, t);
      final localBoxes = localArea == null ? null : [for (final box in cardBoxes) _toLocal(box, t)!];
      var emittedForTile = false;
      var saved = false;

      for (final layer in velloInk.layers) {
        var contour = layer.contourStart;
        for (var f = layer.fillStart; f < layer.fillEnd; f++) {
          final end = contour + velloInk.fillCounts[f];
          ui.Path? path;
          for (var c = contour; c < end; c++) {
            final l = velloInk.contourBounds[c * 4];
            final top = velloInk.contourBounds[c * 4 + 1];
            final r = velloInk.contourBounds[c * 4 + 2];
            final b = velloInk.contourBounds[c * 4 + 3];
            if (localArea != null && (r < localArea.left || l > localArea.right || b < localArea.top || top > localArea.bottom)) {
              continue;
            }
            path ??= ui.Path();
            final start = velloInk.contourOffsets[c];
            final stop = velloInk.contourOffsets[c + 1];
            if (stop - start >= 6) {
              path.moveTo(velloInk.points[start], velloInk.points[start + 1]);
              for (var i = start + 2; i < stop; i += 2) {
                path.lineTo(velloInk.points[i], velloInk.points[i + 1]);
              }
              path.close();
            }
            if (!emittedForTile) {
              if (localBounds == null || (r >= localBounds.left && l <= localBounds.right && b >= localBounds.top && top <= localBounds.bottom)) {
                emittedForTile = true;
              }
            }
            if (!hasInk) {
              if (localBoxes == null) {
                hasInk = true;
              } else {
                for (final box in localBoxes) {
                  if (r >= box.left && l <= box.right && b >= box.top && top <= box.bottom) {
                    hasInk = true;
                    break;
                  }
                }
              }
            }
          }
          if (path != null) {
            if (!saved) {
              canvas
                ..save()
                ..translate(t.translateX, t.translateY)
                ..scale(t.scale);
              saved = true;
            }
            canvas.drawPath(
              path,
              ui.Paint()
                ..color = ui.Color(velloInk.colors[f])
                ..blendMode = layer.blend,
            );
          }
          contour = end;
        }
      }
      if (saved) canvas.restore();
      if (emittedForTile) includedTokens?[tile.id] = tileInk.token;
    }

    return hasInk;
  }

  static void _drawRecordedInk(ui.Canvas canvas, _InkRecording recording, _Moved moved) {
    if (moved.scale == 1.0 && moved.x == 0.0 && moved.y == 0.0) {
      canvas.drawPicture(recording.picture);
      return;
    }
    canvas
      ..save()
      ..translate(moved.x, moved.y)
      ..scale(moved.scale)
      ..drawPicture(recording.picture)
      ..restore();
  }

  static _Moved? _moved(InkMark? from, InkMark? to) {
    if (from == null && to == null) return _unmoved;
    if (from == null || to == null || from.id != to.id) return null;
    final scale = to.scale / from.scale;
    final x = to.x - from.x * scale;
    final y = to.y - from.y * scale;
    return scale.isFinite && scale > 0 && x.isFinite && y.isFinite ? (scale: scale, x: x, y: y) : null;
  }

  static ui.Rect _placedBox(Transform t, ui.Rect box) => ui.Rect.fromLTRB(
    box.left * t.scale + t.translateX,
    box.top * t.scale + t.translateY,
    box.right * t.scale + t.translateX,
    box.bottom * t.scale + t.translateY,
  );

  static ui.Rect? _toLocal(ui.Rect rect, Transform t) {
    if (!rect.isFinite || !t.scale.isFinite || t.scale <= 0 || !t.translateX.isFinite || !t.translateY.isFinite) {
      return null;
    }
    final local = ui.Rect.fromLTRB(
      (rect.left - t.translateX) / t.scale,
      (rect.top - t.translateY) / t.scale,
      (rect.right - t.translateX) / t.scale,
      (rect.bottom - t.translateY) / t.scale,
    );
    return local.isFinite ? local : null;
  }

  static bool tileTouchesBoxes(
    VisibleTile tile,
    ui.Rect bounds,
    List<ui.Rect> boxes,
    bool darkPaper,
    HighlighterOverlap overlap,
    RaisedTileInk? Function(BigInt id) inkOf,
  ) {
    final tileInk = inkOf(tile.id);
    if (tileInk == null || tileInk.box.isEmpty) return false;
    final placed = _placedBox(tile.transform, tileInk.box);
    if (!placed.isFinite) return true;
    if (!placed.overlaps(bounds)) return false;
    final velloInk = tileInk.inkFor(overlap, darkPaper);
    if (velloInk == null) return false;
    final localBounds = _toLocal(bounds, tile.transform);
    if (localBounds == null) return true;
    final localBoxes = [for (final box in boxes) _toLocal(box, tile.transform)!];
    for (var c = 0; c < velloInk.counts.length; c++) {
      final l = velloInk.contourBounds[c * 4];
      final top = velloInk.contourBounds[c * 4 + 1];
      final r = velloInk.contourBounds[c * 4 + 2];
      final b = velloInk.contourBounds[c * 4 + 3];
      if (r < localBounds.left || l > localBounds.right || b < localBounds.top || top > localBounds.bottom) {
        continue;
      }
      for (final box in localBoxes) {
        if (r >= box.left && l <= box.right && b >= box.top && top <= box.bottom) {
          return true;
        }
      }
    }
    return false;
  }
}
