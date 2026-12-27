import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';

enum EmbedCorner { lowerRight, lowerLeft }

bool inWindow(Rect area, Size window) => area.isFinite && area.overlaps(Offset.zero & window);

class EmbedCornerMark extends StatelessWidget {
  const EmbedCornerMark(this.corner, {
    super.key,
    required this.name,
    this.flips = false,
    this.proportional = false,
    required this.onDown,
    required this.onMove,
    required this.onEnd,
    required this.onStep,
  });

  static const side = 48.0;

  final EmbedCorner corner;
  final String name;
  final bool flips;
  final bool proportional;
  final ValueChanged<PointerDownEvent> onDown;
  final ValueChanged<PointerMoveEvent> onMove;
  final ValueChanged<PointerEvent> onEnd;
  final ValueChanged<double> onStep;

  static MouseCursor cursorOf(EmbedCorner corner) => switch (corner) {
    EmbedCorner.lowerRight => SystemMouseCursors.resizeUpLeftDownRight,
    EmbedCorner.lowerLeft => SystemMouseCursors.resizeUpRightDownLeft,
  };

  static Rect centered(EmbedCorner corner, Rect box) => Rect.fromCenter(
    center: corner == EmbedCorner.lowerLeft ? box.bottomLeft : box.bottomRight,
    width: side, height: side,
  );

  static Rect areaOf(EmbedCorner corner, Rect box) {
    final out = math.max(0.0, side * 1.5 - box.width / 2);
    return Rect.fromLTWH(
      corner == EmbedCorner.lowerLeft ? box.left - out : box.right + out - side,
      math.max(box.top, box.bottom - side),
      side,
      side,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final left = corner == EmbedCorner.lowerLeft || proportional;
    final verb = flips && !left ? 'Reshape or flip' : 'Resize';
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: onDown,
      onPointerMove: onMove,
      onPointerUp: onEnd,
      onPointerCancel: onEnd,
      child: MouseRegion(
        cursor: cursorOf(corner),
        child: Semantics(
          label: left ? 'Resize $name, keeping its shape' : '$verb $name',
          onIncrease: () => onStep(1),
          onDecrease: () => onStep(-1),
          child: Tooltip(
            message: left ? 'Resize, keeping the shape' : verb,
            excludeFromSemantics: true,
            waitDuration: const Duration(milliseconds: 800),
            child: Center(child: Container(
              width: 27, height: 27,
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(left ? 14 : 8),
                boxShadow: [BoxShadow(color: t.shadow.withValues(alpha: .19), blurRadius: 5, offset: const Offset(0, 1))],
              ),
              child: left
                  ? Icon(Icons.open_in_full, color: t.selection, size: 16)
                  : Center(child: Container(width: 11, height: 11, decoration: BoxDecoration(
                      border: Border(right: BorderSide(color: t.selection, width: 2), bottom: BorderSide(color: t.selection, width: 2)),
                      borderRadius: const BorderRadius.only(bottomRight: Radius.circular(4)),
                    ))),
            )),
          ),
        ),
      ),
    );
  }
}

Rect scaledFromLeft(Rect from, Offset by, {required double least, double most = double.infinity}) {
  final wanted = 1 + (from.height * by.dy - from.width * by.dx) / (from.width * from.width + from.height * from.height);
  final k = wanted.clamp(least, most < least ? least : most);
  return Rect.fromLTWH(from.right - from.width * k, from.top, from.width * k, from.height * k);
}

const _mostWindowSide = 16000.0;

Rect resizedWindow(Rect from, Offset by, {required double zoom, required Size least}) => Rect.fromLTWH(
  from.left,
  from.top,
  (from.width + by.dx).clamp(least.width * zoom, _mostWindowSide * zoom).toDouble(),
  (from.height + by.dy).clamp(least.height * zoom, _mostWindowSide * zoom).toDouble(),
);
