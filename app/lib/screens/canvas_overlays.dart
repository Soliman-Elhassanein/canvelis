import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/render/flutter_presenter.dart' show selectionRotateHandle;
import '../embeds/floating_layer.dart' show floatingActionsGroup;
import '../settings.dart';
import 'canvas_controls.dart' show CanvasTopBar;
import 'canvas_layout.dart';
import 'pages_panel.dart' show PullToAddPageIndicator;

/// Places the dock along the edge the user chose.
class DockSlot extends StatelessWidget {
  const DockSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l = layout;
    return switch (l.toolPosition) {
      ToolPosition.left => Positioned(left: l.leftSafe, top: l.topDockTop, bottom: l.bottomSafe,
          child: Align(alignment: Alignment.topLeft, child: child)),
      ToolPosition.right => Positioned(right: l.rightSafe, top: l.topDockTop, bottom: l.bottomSafe,
          child: Align(alignment: Alignment.topRight, child: child)),
      ToolPosition.top => Positioned(top: l.topDockTop, left: l.leftSafe, right: l.rightSafe,
          child: Align(alignment: Alignment.topCenter, child: child)),
      ToolPosition.bottom => Positioned(bottom: l.bottomSafe, left: l.leftSafe, right: l.rightSafe,
          child: Align(alignment: Alignment.bottomCenter, child: child)),
    };
  }
}

/// The open tool controls, beside the dock.
class ToolControlsSlot extends StatelessWidget {
  const ToolControlsSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    left: layout.clearLeft,
    right: layout.clearRight,
    top: layout.clearTop,
    bottom: layout.clearBottom,
    child: Align(
      alignment: switch (layout.toolPosition) {
        ToolPosition.left => Alignment.topLeft,
        ToolPosition.right => Alignment.topRight,
        ToolPosition.top => Alignment.topCenter,
        ToolPosition.bottom => Alignment.bottomCenter,
      },
      child: child,
    ),
  );
}

/// The dock's More menu, next to its button: [button] and [dock] are where they are on the canvas,
/// null until measured.
class DockMoreSlot extends StatelessWidget {
  const DockMoreSlot({super.key, required this.layout, required this.button, required this.dock, required this.child});

  final CanvasChromeLayout layout;
  final Rect? button;
  final Rect? dock;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: CustomSingleChildLayout(
      delegate: _DockMoreMenuLayout(
        button: button,
        dock: dock,
        position: layout.toolPosition,
        safePadding: layout.paletteInsets,
        textDirection: Directionality.of(context),
      ),
      child: child,
    ),
  );
}

/// The pull-to-add-page indicator below the last page, whose bottom is at [lastPageBottomY] when
/// known, else above the bottom edge.
class PagePullSlot extends StatelessWidget {
  const PagePullSlot({
    super.key,
    required this.layout,
    required this.overscrollPx,
    required this.lastPageBottomY,
    required this.lastPageCenterX,
  });

  final CanvasChromeLayout layout;
  final double overscrollPx;
  final double? lastPageBottomY;
  final double? lastPageCenterX;

  @override
  Widget build(BuildContext context) {
    final indicator = PullToAddPageIndicator(
      overscrollPx: overscrollPx,
      reducedMotion: MediaQuery.disableAnimationsOf(context),
    );
    final bottomY = lastPageBottomY;
    if (bottomY != null && bottomY.isFinite) {
      final slot = layout.pullSlot(lastPageCenterX);
      return Positioned(
        left: slot.left,
        width: slot.width,
        top: math.max(layout.clearTop, bottomY + 14),
        child: Align(alignment: Alignment.topCenter, child: indicator),
      );
    }
    return Positioned(
      left: layout.clearLeft,
      right: layout.clearRight,
      bottom: layout.bottomSafe +
          (layout.toolPosition == ToolPosition.bottom ? CanvasChromeLayout.dockReach + 12 : 16),
      child: Align(alignment: Alignment.bottomCenter, child: indicator),
    );
  }
}

/// Screen reader targets on the selection's handles, which the canvas paints.
List<Widget> selectionHandleLabels(Rect box, {required bool image, required int selected}) => [
  for (final (at, label) in [
    (box.topLeft, 'Resize from top left corner'),
    (box.topRight, 'Resize from top right corner'),
    (box.bottomRight, 'Resize from bottom right corner'),
    (box.bottomLeft, 'Resize from bottom left corner'),
    (box.center, image ? 'Move selection' : 'Move selection, $selected ${selected == 1 ? 'stroke' : 'strokes'} selected'),
    if (!image) (box.topCenter.translate(0, -selectionRotateHandle), 'Rotate selection'),
  ])
    Positioned(
      left: at.dx - 24,
      top: at.dy - 24,
      width: 48,
      height: 48,
      child: IgnorePointer(child: Semantics(container: true, label: label, child: const SizedBox.expand())),
    ),
];

/// The canvas toast, below the top bar and clear of the dock.
class CanvasToastSlot extends StatelessWidget {
  const CanvasToastSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l = layout;
    return PositionedDirectional(
      top: l.toolPosition == ToolPosition.top ? l.zoomTop : l.topSafe + CanvasTopBar.actionSize + 8,
      start: l.rtl ? l.clearRight : l.clearLeft,
      end: l.rtl ? l.clearLeft : l.clearRight,
      child: Align(alignment: AlignmentDirectional.topStart, child: child),
    );
  }
}

/// A floating image's Layer menu below [anchor], closed by a press outside it.
class LayerMenuSlot extends StatelessWidget {
  const LayerMenuSlot({super.key, required this.anchor, required this.focus, required this.onDismiss, required this.child});

  final Rect anchor;
  final FocusScopeNode focus;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: CustomSingleChildLayout(
      delegate: _AnchoredMenuLayout(anchor),
      child: TapRegion(
        groupId: floatingActionsGroup,
        onTapOutside: (_) => onDismiss(),
        child: FocusScope(node: focus, child: child),
      ),
    ),
  );
}

class _DockMoreMenuLayout extends SingleChildLayoutDelegate {
  const _DockMoreMenuLayout({
    required this.button,
    required this.dock,
    required this.position,
    required this.safePadding,
    required this.textDirection,
  });

  final Rect? button;
  final Rect? dock;
  final ToolPosition position;
  final EdgeInsets safePadding;
  final TextDirection textDirection;

  static const double _gap = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints.loose(
    Size(
      math.max(0.0, constraints.maxWidth - safePadding.horizontal),
      math.max(0.0, constraints.maxHeight - safePadding.vertical),
    ),
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safePadding.left;
    final maxX = math.max(minX, size.width - safePadding.right - childSize.width);
    final minY = safePadding.top;
    final maxY = math.max(minY, size.height - safePadding.bottom - childSize.height);
    final rtl = textDirection == TextDirection.rtl;
    final button = this.button;
    final dock = this.dock;
    if (button == null || dock == null) {
      return switch (position) {
        ToolPosition.top => Offset(rtl ? minX : maxX, minY),
        ToolPosition.bottom => Offset(rtl ? minX : maxX, maxY),
        ToolPosition.left => Offset(minX, minY),
        ToolPosition.right => Offset(maxX, minY),
      };
    }

    final (double x, double y) = switch (position) {
      ToolPosition.top => (rtl ? button.left : button.right - childSize.width, dock.bottom + _gap),
      ToolPosition.bottom => (rtl ? button.left : button.right - childSize.width, dock.top - _gap - childSize.height),
      ToolPosition.left => dock.bottom + _gap + childSize.height <= size.height - safePadding.bottom
          ? (dock.left, dock.bottom + _gap)
          : (dock.right + _gap, button.bottom - childSize.height),
      ToolPosition.right => dock.bottom + _gap + childSize.height <= size.height - safePadding.bottom
          ? (dock.right - childSize.width, dock.bottom + _gap)
          : (dock.left - _gap - childSize.width, button.bottom - childSize.height),
    };
    return Offset(x.clamp(minX, maxX), y.clamp(minY, maxY));
  }

  @override
  bool shouldRelayout(_DockMoreMenuLayout oldDelegate) =>
      button != oldDelegate.button ||
      dock != oldDelegate.dock ||
      position != oldDelegate.position ||
      safePadding != oldDelegate.safePadding ||
      textDirection != oldDelegate.textDirection;
}

/// Places a menu below [anchor], or above it when there is no room, kept 8 px inside the screen.
class _AnchoredMenuLayout extends SingleChildLayoutDelegate {
  const _AnchoredMenuLayout(this.anchor);

  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    var y = anchor.bottom + 6;
    if (y + childSize.height > size.height - 8) y = anchor.top - childSize.height - 6;
    return Offset(
      (anchor.center.dx - childSize.width / 2).clamp(8, math.max(8, size.width - childSize.width - 8)),
      y.clamp(8, math.max(8, size.height - childSize.height - 8)),
    );
  }

  @override
  bool shouldRelayout(_AnchoredMenuLayout old) => old.anchor != anchor;
}

/// Centers the view lock pill, when there is one, at the top of the free canvas area.
class ViewLockSlot extends StatelessWidget {
  const ViewLockSlot({super.key, required this.layout, this.child});

  final CanvasChromeLayout layout;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Positioned(
    top: layout.zoomTop,
    left: layout.clearLeft,
    right: layout.clearRight,
    child: Align(
      alignment: Alignment.topCenter,
      child: Column(mainAxisSize: MainAxisSize.min, children: [?child]),
    ),
  );
}

/// Places the zoom gauge on its side of the canvas.
class GaugeSlot extends StatelessWidget {
  const GaugeSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    top: layout.gaugeTop,
    left: layout.gaugeOnLeft ? layout.gaugeInset : null,
    right: layout.gaugeOnLeft ? null : layout.gaugeInset,
    child: child,
  );
}

/// The id, text and key of the one-time hint for the Pen's or the Highlighter's menu.
({String id, String text, Key key}) toolMenuHint({required bool highlighter}) => highlighter
    ? (id: 'highlighterMenuHint', text: 'Press or press and hold to open the highlighter menu',
        key: const ValueKey('highlighter-menu-hint'))
    : (id: 'penMenuHint', text: 'Press or press and hold to open the pen menu',
        key: const ValueKey('pen-menu-hint'));

/// Places a one-time hint: centered under the top dock, or [bottom], above the bottom dock.
class HintSlot extends StatelessWidget {
  const HintSlot({super.key, required this.layout, required this.child}) : bottom = false;
  const HintSlot.bottom({super.key, required this.layout, required this.child}) : bottom = true;

  final CanvasChromeLayout layout;
  final bool bottom;
  final Widget child;

  @override
  Widget build(BuildContext context) => bottom
      ? Positioned(
          left: layout.clearLeft + 8,
          right: layout.clearRight + 8,
          bottom: layout.bottomSafe +
              (layout.toolPosition == ToolPosition.bottom ? CanvasChromeLayout.dockReach + 18 : 16),
          child: Align(alignment: Alignment.bottomCenter, child: child),
        )
      : Positioned(top: layout.topDockTop + 8, left: 0, right: 0, child: Center(child: child));
}
