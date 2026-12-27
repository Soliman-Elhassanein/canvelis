import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/render/flutter_presenter.dart' show moveHandle, rotateHandle;
import '../embeds/embed_corner.dart' show inWindow;
import '../embeds/floating_layer.dart' show floatingActionsGroup;
import '../settings.dart';
import 'canvas_layout.dart';
import 'pages_panel.dart' show PullToAddPageIndicator;

class DockSlot extends StatelessWidget {
  const DockSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l = layout;
    return switch (l.toolPosition) {
      ToolPosition.left => Positioned(left: l.leftSafe, top: l.dockTop, bottom: l.bottomSafe,
          child: Align(alignment: Alignment.topLeft, child: child)),
      ToolPosition.right => Positioned(right: l.rightSafe, top: l.dockTop, bottom: l.bottomSafe,
          child: Align(alignment: Alignment.topRight, child: child)),
      ToolPosition.top => Positioned(top: l.dockTop, left: l.leftSafe, right: l.rightSafe,
          child: Align(alignment: Alignment.topCenter, child: child)),
      ToolPosition.bottom => Positioned(bottom: l.bottomSafe, left: l.leftSafe, right: l.rightSafe,
          child: Align(alignment: Alignment.bottomCenter, child: child)),
    };
  }
}

class ToolControlsSlot extends StatelessWidget {
  const ToolControlsSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    left: layout.clearLeft,
    right: layout.clearRight,
    top: switch (layout.toolPosition) {
      ToolPosition.left || ToolPosition.right => layout.dockTop,
      ToolPosition.top || ToolPosition.bottom => layout.clearTop,
    },
    bottom: layout.clearBottom,
    child: _aligned(),
  );

  Widget _aligned() {
    final alignment = switch (layout.toolPosition) {
      ToolPosition.left => layout.compact ? Alignment.centerLeft : Alignment.topLeft,
      ToolPosition.right => layout.compact ? Alignment.centerRight : Alignment.topRight,
      ToolPosition.top => Alignment.topCenter,
      ToolPosition.bottom => Alignment.bottomCenter,
    };
    final aligned = Align(alignment: alignment, child: child);
    if (!layout.compact || layout.cell <= 44) return aligned;
    return LayoutBuilder(builder: (context, limits) => FittedBox(
      child: SizedBox.fromSize(size: limits.biggest * (44 / layout.cell), child: aligned),
    ));
  }
}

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

class PagePullSlot extends StatelessWidget {
  const PagePullSlot({
    super.key,
    required this.layout,
    required this.progress,
    required this.lastPageBottomY,
    required this.lastPageCenterX,
  });

  final CanvasChromeLayout layout;
  final double progress;
  final double? lastPageBottomY;
  final double? lastPageCenterX;

  @override
  Widget build(BuildContext context) {
    final indicator = PullToAddPageIndicator(
      progress: progress,
      reducedMotion: MediaQuery.disableAnimationsOf(context),
    );
    final bottomY = lastPageBottomY;
    if (bottomY != null && bottomY.isFinite) {
      final slot = layout.pullSlot(lastPageCenterX);
      return Positioned(
        left: slot.left,
        width: slot.width,
        top: math.max(layout.clearTop, layout.compact
            ? math.min(bottomY + 14, layout.viewport.height - layout.clearBottom - 96)
            : bottomY + 14),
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

List<Widget> selectionHandleLabels(Rect box, {required Size window, required bool image, required int selected}) => [
  for (final (area, label) in [
    (moveHandle(box), image ? 'Move selection' : 'Move selection, $selected ${selected == 1 ? 'stroke' : 'strokes'} selected'),
    if (!image) (rotateHandle(box), 'Rotate selection'),
  ])
    if (inWindow(area, window)) Positioned.fromRect(
      rect: area,
      child: IgnorePointer(child: Semantics(container: true, label: label, child: const SizedBox.expand())),
    ),
];

class CanvasToastSlot extends StatelessWidget {
  const CanvasToastSlot({super.key, required this.layout, required this.child});

  final CanvasChromeLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l = layout;
    return PositionedDirectional(
      top: l.toolPosition == ToolPosition.top ? l.clearTop : l.titleBottom + 8,
      start: l.rtl ? l.clearRight : l.clearLeft,
      end: l.rtl ? l.clearLeft : l.clearRight,
      child: Align(alignment: AlignmentDirectional.topStart, child: child),
    );
  }
}

class LayerMenuSlot extends StatelessWidget {
  const LayerMenuSlot({super.key, required this.scale, required this.anchor, required this.focus, required this.onDismiss, required this.child});

  final double scale;
  final Rect anchor;
  final FocusScopeNode focus;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: CustomSingleChildLayout(
      delegate: _AnchoredMenuLayout(anchor, scale),
      child: TapRegion(
        groupId: floatingActionsGroup,
        onTapOutside: (_) => onDismiss(),
        child: Transform.scale(scale: scale, alignment: Alignment.topLeft, child: FocusScope(node: focus, child: child)),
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

class _AnchoredMenuLayout extends SingleChildLayoutDelegate {
  const _AnchoredMenuLayout(this.anchor, this.scale);

  final double scale;

  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    childSize *= scale;
    var y = anchor.bottom + 6 * scale;
    if (y + childSize.height > size.height - 8) y = anchor.top - childSize.height - 6 * scale;
    return Offset(
      (anchor.center.dx - childSize.width / 2).clamp(8, math.max(8, size.width - childSize.width - 8)),
      y.clamp(8, math.max(8, size.height - childSize.height - 8)),
    );
  }

  @override
  bool shouldRelayout(_AnchoredMenuLayout old) => old.anchor != anchor || old.scale != scale;
}

class ViewLockSlot extends StatelessWidget {
  const ViewLockSlot({super.key, required this.layout, this.child});

  final CanvasChromeLayout layout;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Positioned(
    top: layout.clearTop,
    left: layout.clearLeft,
    right: layout.clearRight,
    child: Align(
      alignment: Alignment.topCenter,
      child: Column(mainAxisSize: MainAxisSize.min, children: [?child]),
    ),
  );
}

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

({String id, String text, Key key}) toolMenuHint({required bool highlighter}) => highlighter
    ? (id: 'highlighterMenuHint', text: 'Press or press and hold to open the highlighter menu',
        key: const ValueKey('highlighter-menu-hint'))
    : (id: 'penMenuHint', text: 'Press or press and hold to open the pen menu',
        key: const ValueKey('pen-menu-hint'));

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
      : Positioned(top: layout.clearTop + 8, left: 0, right: 0, child: Center(child: child));
}
