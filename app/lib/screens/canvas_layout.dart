import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../canvas/render/flutter_presenter.dart' show selectionRotateHandle;
import '../embeds/minimized_button.dart';
import '../settings.dart';
import 'canvas_controls.dart' show CanvasTopBar, SelectionActionBar;
import 'depth_gauge.dart';
import 'inspector.dart';
import 'minimap.dart';

/// Where the canvas screen's chrome goes for one frame: the safe edges, the dock, the zoom gauge,
/// the minimap, the floating palette, the floating image area and the selection bar. Geometry only,
/// from the viewport, the system padding and the user's placement choices.
class CanvasChromeLayout {
  CanvasChromeLayout({
    required this.viewport,
    required EdgeInsets padding,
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

  /// How far a side dock reaches into the canvas from its edge.
  static const dockReach = 64.0;

  final Size viewport;
  final ToolPosition toolPosition;
  final ZoomGaugePosition gaugePosition;
  final bool rtl;
  final bool minimapVisible;
  final MinimapPosition minimapPosition;

  /// Some floating image is minimized to the button in the corner.
  final bool hasMinimized;
  final bool inspectorOpen;

  final double topSafe;
  final double leftSafe;
  final double rightSafe;
  final double bottomSafe;

  bool get wide => viewport.width >= 720;

  double _reach(ToolPosition side) => toolPosition == side ? dockReach : 0;

  /// The edges of the canvas left clear of the system padding and the dock.
  late final double clearLeft = leftSafe + _reach(ToolPosition.left);
  late final double clearRight = rightSafe + _reach(ToolPosition.right);
  late final double topDockTop = topSafe + CanvasTopBar.actionSize + (toolPosition == ToolPosition.top ? 8 : 14);
  late final double clearTop = topDockTop + _reach(ToolPosition.top);
  late final double clearBottom = bottomSafe + _reach(ToolPosition.bottom);

  /// Where the view lock pill and, with the dock on top, the toast start.
  late final double zoomTop = toolPosition == ToolPosition.top ? topDockTop + 64 : topDockTop;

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

  /// How far the gauge and its zoom labels, which reach in from it, cover the canvas from its edge.
  late final double gaugeReach = gaugeVisible ? gaugeInset + DepthGauge.width + 6 + 48 : 0.0;

  late final EdgeInsets paletteInsets = EdgeInsets.fromLTRB(leftSafe, topSafe, rightSafe, bottomSafe);
  late final Size paletteField = Size(
    math.max(0.0, viewport.width - paletteInsets.horizontal),
    math.max(0.0, viewport.height - paletteInsets.vertical),
  );
  late final Offset paletteInitialPosition = Offset(
    _reach(ToolPosition.left) + math.min(64, paletteField.width * 0.055),
    math.max(toolPosition == ToolPosition.top ? topDockTop + dockReach - topSafe : 72.0, paletteField.height * 0.24),
  );

  late final _areas = _floatingAreas();

  /// Where floating images may lie: clear of the dock, the gauge, the inspector and the minimized
  /// images button.
  Rect get floatingArea => _areas.floating;

  /// [floatingArea] as it is with the inspector closed.
  Rect get areaWithoutInspector => _areas.withoutInspector;

  /// The bottom of the minimized images button.
  double get minimizedBottom => _areas.minimizedBottom;

  /// The minimized images button fits.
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

  /// Where the selection's action bar goes: above the selection [box], else below it, kept clear of
  /// the dock. With an [image] selected it also keeps clear of the zoom gauge and the minimized
  /// images button, in two rows when one does not fit. [oneImage] means one image alone is selected.
  ({Offset at, bool twoRows}) selectionBar(Rect box, {required bool image, required bool oneImage}) {
    var minX = clearLeft + 8;
    var right = viewport.width - clearRight - 8;
    var twoRows = false;
    if (image) {
      minX = math.max(minX, gaugeOnLeft ? gaugeReach + 8 : 0.0);
      right = math.min(right, gaugeOnLeft ? right : viewport.width - gaugeReach - 8);
      twoRows = right - minX < SelectionActionBar.sizeFor(image: oneImage).width;
    }
    final bar = SelectionActionBar.sizeFor(image: oneImage, twoRows: twoRows);
    var maxX = right - bar.width;
    // Too narrow to keep clear of a side dock: stay on screen.
    if (maxX < minX) (minX, maxX) = (leftSafe + 8, viewport.width - rightSafe - 8 - bar.width);
    final minY = clearTop;
    final bottom = image && showMinimized ? floatingArea.bottom : viewport.height - clearBottom;
    final maxY = bottom - bar.height;
    final above = box.top - selectionRotateHandle - 16 - 8 - bar.height;
    final y = above >= minY ? above : box.bottom + 16;
    return (
      at: Offset((box.center.dx - bar.width / 2).clamp(minX, math.max(minX, maxX)), y.clamp(minY, math.max(minY, maxY))),
      twoRows: twoRows,
    );
  }

  /// The slot of the pull-to-add-page indicator: centered under the last page at
  /// [lastPageCenterX], or mid-canvas when that is unknown, and kept clear of the dock.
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
