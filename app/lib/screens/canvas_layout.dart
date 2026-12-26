import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../canvas/render/flutter_presenter.dart' show selectionRotateHandle;
import '../embeds/embed_corner.dart' show EmbedCornerMark;
import '../embeds/minimized_button.dart';
import '../settings.dart';
import 'canvas_controls.dart' show CanvasTopBar, SelectionActionBar;
import 'canvas_dock.dart' show CanvasDock;
import 'depth_gauge.dart';
import 'inspector.dart';
import 'minimap.dart';

class CanvasChromeLayout {
  CanvasChromeLayout({
    required this.viewport,
    this.compact = false,
    this.cell = 44,
    required EdgeInsets padding,
    required this.titleWidth,
    required this.toolPosition,
    required this.gaugePosition,
    required this.rtl,
    required this.minimapVisible,
    required this.minimapPosition,
    required this.hasMinimized,
    required this.inspectorOpen,
  }) : topSafe = padding.top + 8,
       leftSafe = padding.left + 8,
       rightSafe = padding.right + 8,
       bottomSafe = padding.bottom + 8;

  static const dockReach = 64.0;

  final bool compact;
  final double cell;
  bool get vertical => toolPosition == ToolPosition.left || toolPosition == ToolPosition.right;

  late final Rect compactRect = _compactRect();
  Rect _compactRect() {
    final area = Rect.fromLTRB(leftSafe, topSafe, viewport.width - rightSafe, viewport.height - bottomSafe);
    final slots = ((vertical ? area.height : area.width) / cell).floor();
    final count = slots >= 6 ? 6 : slots.clamp(1, 3);
    final length = count * cell;
    final breadth = (6 / count).ceil() * cell;
    final alignment = switch (toolPosition) {
      ToolPosition.left => Alignment.centerLeft,
      ToolPosition.right => Alignment.centerRight,
      ToolPosition.top => Alignment.topCenter,
      ToolPosition.bottom => Alignment.bottomCenter,
    };
    return alignment.inscribe(vertical ? Size(breadth, length) : Size(length, breadth), area);
  }

  final Size viewport;
  final double titleWidth;
  final ToolPosition toolPosition;
  final ZoomGaugePosition gaugePosition;
  final bool rtl;
  final bool minimapVisible;
  final MinimapPosition minimapPosition;

  final bool hasMinimized;
  final bool inspectorOpen;

  final double topSafe;
  final double leftSafe;
  final double rightSafe;
  final double bottomSafe;

  bool get wide => viewport.width >= 720;

  double _reach(ToolPosition side) => toolPosition != side ? 0 : !compact ? dockReach
      : (vertical ? compactRect.width : compactRect.height) + 8;

  late final double clearLeft = leftSafe + _reach(ToolPosition.left);
  late final double clearRight = rightSafe + _reach(ToolPosition.right);
  late final double titleBottom = topSafe + (compact ? 0 : CanvasTopBar.actionSize);
  late final bool _dockFitsTitleRow = math.max(titleWidth, CanvasTopBar.optionsWidth) + 12 <=
      (viewport.width - leftSafe - rightSafe - CanvasDock.length) / 2;
  late final double dockTop = compact ? topSafe : toolPosition == ToolPosition.top
      ? (_dockFitsTitleRow ? topSafe : titleBottom + 8)
      : math.max(clearTop, (topSafe + viewport.height - bottomSafe - CanvasDock.length) / 2);
  late final double clearTop = compact ? topSafe + _reach(ToolPosition.top) : toolPosition == ToolPosition.top ? dockTop + dockReach : titleBottom + 14;
  late final double clearBottom = bottomSafe + _reach(ToolPosition.bottom);

  late final Alignment minimapCorner = switch (minimapPosition) {
    MinimapPosition.topLeft => Alignment.topLeft,
    MinimapPosition.topRight => Alignment.topRight,
    MinimapPosition.bottomLeft => Alignment.bottomLeft,
    MinimapPosition.bottomRight || MinimapPosition.off => Alignment.bottomRight,
  };
  bool get _minimapOnTop => minimapCorner.y < 0;
  bool get _minimapOnLeft => minimapCorner.x < 0;

  late final EdgeInsets minimapInsets = EdgeInsets.fromLTRB(clearLeft, clearTop, clearRight,
      clearBottom + (hasMinimized && !_minimapOnLeft ? MinimizedButton.height + 8 : 0));

  late final bool gaugeOnLeft = gaugePosition == ZoomGaugePosition.left;
  bool get _mapSharesGaugeEdge => minimapVisible && _minimapOnLeft == gaugeOnLeft;
  late final double _gaugeTopLimit = clearTop +
      (_mapSharesGaugeEdge && _minimapOnTop ? CanvasMinimapOverlay.compactSizeForWidth(viewport.width).height + 12 : 0);
  late final double _gaugeBottomLimit =
      viewport.height - clearBottom - (_mapSharesGaugeEdge && !_minimapOnTop ? 200 : 8);
  late final double gaugeHeight = math.max(0.0,
      math.min(viewport.height * 0.6, math.min(460.0, _gaugeBottomLimit - _gaugeTopLimit)));
  late final double gaugeTop = (_gaugeTopLimit + _gaugeBottomLimit - gaugeHeight) / 2;
  late final double gaugeInset = gaugeOnLeft ? leftSafe : rightSafe;
  late final bool gaugeVisible = gaugePosition != ZoomGaugePosition.off && gaugeHeight >= 4 * DepthGauge.width;

  late final double gaugeReach = gaugeVisible ? gaugeInset + DepthGauge.width + 6 + 48 : 0.0;

  late final EdgeInsets paletteInsets = EdgeInsets.fromLTRB(leftSafe, topSafe, rightSafe, bottomSafe);
  late final Size paletteField = Size(
    math.max(0.0, viewport.width - paletteInsets.horizontal),
    math.max(0.0, viewport.height - paletteInsets.vertical),
  );
  late final Offset paletteInitialPosition = Offset(
    _reach(ToolPosition.left) + math.min(64, paletteField.width * 0.055),
    math.max(toolPosition == ToolPosition.top ? clearTop - topSafe : 72.0, paletteField.height * 0.24),
  );

  late final _areas = _floatingAreas();

  Rect get floatingArea => _areas.floating;

  Rect get areaWithoutInspector => _areas.withoutInspector;

  double get minimizedBottom => _areas.minimizedBottom;

  bool get showMinimized => _areas.showMinimized;

  ({Rect floating, Rect withoutInspector, double minimizedBottom, bool showMinimized}) _floatingAreas() {
    var area = Rect.fromLTRB(clearLeft, clearTop, viewport.width - clearRight, viewport.height - clearBottom);
    if (gaugeVisible) {
      area = gaugeOnLeft
          ? Rect.fromLTRB(math.max(area.left, gaugeReach), area.top, area.right, area.bottom)
          : Rect.fromLTRB(area.left, area.top, math.min(area.right, viewport.width - gaugeReach), area.bottom);
    }
    const minimizedRoom = MinimizedButton.height + 8;
    var withoutInspector = area;
    if (hasMinimized && area.height >= minimizedRoom) {
      withoutInspector = Rect.fromLTRB(area.left, area.top, area.right, area.bottom - minimizedRoom);
    }
    if (inspectorOpen) {
      area = !wide
          ? Rect.fromLTRB(area.left, area.top, area.right, math.min(area.bottom, viewport.height * 0.4 - 8))
          : rtl
              ? Rect.fromLTRB(math.max(area.left, Inspector.width + 8), area.top, area.right, area.bottom)
              : Rect.fromLTRB(area.left, area.top, math.min(area.right, viewport.width - Inspector.width - 8),
                  area.bottom);
    }
    final minimizedBottom = area.bottom;
    final showMinimized = hasMinimized && area.height >= minimizedRoom;
    if (showMinimized) area = Rect.fromLTRB(area.left, area.top, area.right, area.bottom - minimizedRoom);
    return (floating: area, withoutInspector: withoutInspector, minimizedBottom: minimizedBottom,
        showMinimized: showMinimized);
  }

  double get actionScale => compact ? math.max(1, cell / 48) : 1;

  double actionWidth(bool image) => math.min((48 * (image ? 7 : 5) + 8) * actionScale,
      math.max(0, floatingArea.width - 16));

  ({Offset at, bool twoRows}) selectionBar(Rect box, {required bool image, required bool oneImage, bool floats = true}) {
    final left = math.max(clearLeft, gaugeOnLeft ? gaugeReach : 0.0);
    var minX = left + 8;
    final right = viewport.width - math.max(clearRight, gaugeOnLeft ? 0.0 : gaugeReach) - 8;
    final twoRows = right - minX < SelectionActionBar.sizeFor(image: oneImage, floats: floats).width;
    final bar = compact ? Size(actionWidth(oneImage), 56 * actionScale) : SelectionActionBar.sizeFor(image: oneImage, floats: floats, twoRows: twoRows);
    var maxX = right - bar.width;
    if (maxX < minX) (minX, maxX) = (leftSafe + 8, viewport.width - rightSafe - 8 - bar.width);
    final minY = clearTop;
    final bottom = compact || image && showMinimized ? floatingArea.bottom : viewport.height - clearBottom;
    final maxY = bottom - bar.height;
    final above = box.top - (image ? 0 : selectionRotateHandle) - 16 - 8 - bar.height;
    final below = box.bottom + 16;
    final y = above >= minY ? above : below <= maxY ? below : box.bottom - EmbedCornerMark.side - 8 - bar.height;
    return (
      at: Offset((box.center.dx - bar.width / 2).clamp(minX, math.max(minX, maxX)), y.clamp(minY, math.max(minY, maxY))),
      twoRows: twoRows,
    );
  }

  ({double left, double width}) pullSlot(double? lastPageCenterX) {
    final safeLeft = minimapInsets.left;
    final safeRight = viewport.width - minimapInsets.right;
    final width = math.min(220.0, math.max(0.0, safeRight - safeLeft));
    final half = width / 2.0;
    final fallback = (safeLeft + safeRight) / 2.0;
    final raw = lastPageCenterX ?? fallback;
    final center = (raw.isFinite ? raw : fallback)
        .clamp(math.min(fallback, safeLeft + half), math.max(fallback, safeRight - half));
    return (left: center - half, width: width);
  }
}
