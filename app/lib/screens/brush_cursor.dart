import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// Screen-pixel diameter matching the core's `ERASER_RADIUS_PX` (8.0 px).
const double eraserCursorDiameterPx = 16.0;

/// Draws a contrast dual-ring cursor matching the active brush or eraser width over the canvas.
class BrushCursorOverlay extends StatelessWidget {
  const BrushCursorOverlay({
    super.key,
    required this.position,
    required this.diameter,
    required this.visible,
  });

  final ValueListenable<Offset?> position;
  final double diameter;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        painter: _BrushCursorPainter(
          position: position,
          diameter: diameter,
          visible: visible,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _BrushCursorPainter extends CustomPainter {
  _BrushCursorPainter({
    required this.position,
    required this.diameter,
    required this.visible,
  }) : super(repaint: position);

  final ValueListenable<Offset?> position;
  final double diameter;
  final bool visible;

  @override
  void paint(Canvas canvas, Size size) {
    if (!visible) return;
    final pos = position.value;
    if (pos == null) return;
    final radius = math.max(diameter / 2.0, 2.5);
    canvas.drawCircle(
      pos,
      radius + 0.5,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..isAntiAlias = true,
    );
    canvas.drawCircle(
      pos,
      radius - 0.5,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(_BrushCursorPainter oldDelegate) =>
      oldDelegate.position != position ||
      oldDelegate.diameter != diameter ||
      oldDelegate.visible != visible;
}
