import 'package:flutter/foundation.dart' show listEquals;

import '../../src/rust/api.dart';
import '../../src/rust/scene.dart';
import '../../src/rust/stroke.dart';

bool sameFrame(FrameOut last, FrameOut next) =>
    next.changed == null &&
    last.mark == next.mark &&
    listEquals(last.replay, next.replay) &&
    last.assistantRevision == next.assistantRevision &&
    last.assistantPin == next.assistantPin &&
    last.presentationEpoch == next.presentationEpoch &&
    last.viewRevision == next.viewRevision &&
    last.rested == next.rested &&
    _all(last.pinnedEmbeds, next.pinnedEmbeds, _sameEmbed) &&
    _all(last.floatingEmbeds, next.floatingEmbeds, _sameWindow) &&
    _all(last.tiles, next.tiles, _sameTile) &&
    _noStroke(last.activeMesh, last.activeStyle, last.activeFill, last.activeTransform) &&
    _noStroke(next.activeMesh, next.activeStyle, next.activeFill, next.activeTransform) &&
    last.activeTip == next.activeTip &&
    last.activeLast == next.activeLast &&
    _sameSelection(last.selection, next.selection) &&
    last.spaceKind == next.spaceKind &&
    last.infinitePaper == next.infinitePaper &&
    last.infinitePattern == next.infinitePattern &&
    _all(last.pages, next.pages, _samePage) &&
    last.activePageIndex == next.activePageIndex &&
    last.pageCount == next.pageCount &&
    last.lastPageBottomY == next.lastPageBottomY &&
    last.tileList == next.tileList &&
    last.tilesChangedOnly == next.tilesChangedOnly;

bool _all<T>(List<T> last, List<T> next, bool Function(T last, T next) same) {
  if (last.length != next.length) return false;
  for (var i = 0; i < last.length; i++) {
    if (!same(last[i], next[i])) return false;
  }
  return true;
}

bool _noStroke(Mesh activeMesh, StyleRun? activeStyle, StyleRun? activeFill, Transform? activeTransform) =>
    activeTransform == null && activeStyle == null && activeFill == null &&
    activeMesh.indices.isEmpty && activeMesh.outlineCounts.isEmpty;

bool _samePage(PageFrameOut last, PageFrameOut next) =>
    _all(last.pinnedEmbeds, next.pinnedEmbeds, _sameEmbed) &&
    last.pageId == next.pageId &&
    last.pageNumber == next.pageNumber &&
    listEquals(last.rectScreen, next.rectScreen) &&
    last.paper == next.paper &&
    _all(last.tiles, next.tiles, _sameTile) &&
    _noStroke(last.activeMesh, last.activeStyle, last.activeFill, last.activeTransform) &&
    _noStroke(next.activeMesh, next.activeStyle, next.activeFill, next.activeTransform) &&
    _sameSelection(last.selection, next.selection) &&
    last.hasOverflow == next.hasOverflow;

bool _sameTile(VisibleTile last, VisibleTile next) =>
    last.id == next.id &&
    last.transform == next.transform &&
    next.changedMesh == null &&
    next.changedStyles == null &&
    listEquals(last.bounds, next.bounds) &&
    last.contentGeneration == next.contentGeneration &&
    next.clonedFrom == null &&
    last.base == next.base &&
    next.addedMesh == null &&
    next.addedStyles == null &&
    next.addedAfter == null;

bool _sameSelection(SelectionOut? last, SelectionOut? next) =>
    last == null && next == null ||
    last != null &&
        next != null &&
        listEquals(last.outline, next.outline) &&
        listEquals(last.bounds, next.bounds) &&
        next.mesh == null &&
        next.styles == null &&
        next.lifted == null &&
        listEquals(last.pivot, next.pivot) &&
        last.scale == next.scale &&
        last.angle == next.angle &&
        listEquals(last.moved, next.moved) &&
        last.hasEmbed == next.hasEmbed &&
        last.hasInk == next.hasInk &&
        last.paperColor == next.paperColor &&
        last.stretch == next.stretch;

bool _sameEmbed(EmbedFrame last, EmbedFrame next) =>
    last.id == next.id &&
    last.name == next.name &&
    last.assetId == next.assetId &&
    last.mapRevision == next.mapRevision &&
    last.textStamp == next.textStamp &&
    last.sound == next.sound &&
    last.kind == next.kind &&
    last.pageWidth == next.pageWidth &&
    listEquals(last.rect, next.rect) &&
    last.damaged == next.damaged &&
    last.selected == next.selected &&
    last.inkFrom == next.inkFrom &&
    last.barInkFrom == next.barInkFrom &&
    last.seeThrough == next.seeThrough &&
    last.fullLength == next.fullLength;

bool _sameWindow(FloatingEmbedOut last, FloatingEmbedOut next) =>
    last.id == next.id &&
    last.assetId == next.assetId &&
    last.kind == next.kind &&
    last.name == next.name &&
    last.textStamp == next.textStamp &&
    last.pageWidth == next.pageWidth &&
    listEquals(last.rect, next.rect) &&
    last.state == next.state &&
    last.damaged == next.damaged;
