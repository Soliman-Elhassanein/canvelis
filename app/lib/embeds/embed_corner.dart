import 'package:flutter/material.dart';

enum EmbedCorner { lowerRight, lowerLeft }

class EmbedCornerMark extends StatelessWidget {
  const EmbedCornerMark(this.corner, {super.key, required this.name, required this.onStep});

  static const side = 48.0;

  final EmbedCorner corner;
  final String name;
  final ValueChanged<double> onStep;

  static MouseCursor cursorOf(EmbedCorner corner) => switch (corner) {
    EmbedCorner.lowerRight => SystemMouseCursors.resizeUpLeftDownRight,
    EmbedCorner.lowerLeft => SystemMouseCursors.resizeUpRightDownLeft,
  };

  @override
  Widget build(BuildContext context) {
    final left = corner == EmbedCorner.lowerLeft;
    return Semantics(
      label: left ? 'Resize $name, keeping its shape' : 'Resize $name',
      onIncrease: () => onStep(1),
      onDecrease: () => onStep(-1),
      child: Tooltip(
        message: left ? 'Resize, keeping the shape' : 'Resize',
        excludeFromSemantics: true,
        waitDuration: const Duration(milliseconds: 800),
        child: CustomPaint(size: Size.infinite, painter: left ? const _ScaleMark() : const _ResizeMark()),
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

class _ResizeMark extends CustomPainter {
  const _ResizeMark();

  @override
  void paint(Canvas canvas, Size size) {
    final corner = Offset(size.width - 8, size.height - 8);
    final path = Path()
      ..moveTo(corner.dx, corner.dy - 14)
      ..lineTo(corner.dx, corner.dy - 5)
      ..arcToPoint(corner.translate(-5, 0), radius: const Radius.circular(5))
      ..lineTo(corner.dx - 14, corner.dy);
    _paintMark(canvas, path, 4);
  }

  @override
  bool shouldRepaint(_ResizeMark old) => false;
}

class _ScaleMark extends CustomPainter {
  const _ScaleMark();

  @override
  void paint(Canvas canvas, Size size) {
    const reach = 10.0;
    const head = 5.5;
    final low = Offset(9, size.height - 9);
    final high = low.translate(reach, -reach);
    _paintMark(canvas, Path()
      ..moveTo(low.dx, low.dy)
      ..lineTo(high.dx, high.dy)
      ..moveTo(high.dx - head, high.dy)
      ..lineTo(high.dx, high.dy)
      ..lineTo(high.dx, high.dy + head)
      ..moveTo(low.dx, low.dy - head)
      ..lineTo(low.dx, low.dy)
      ..lineTo(low.dx + head, low.dy), 2);
  }

  @override
  bool shouldRepaint(_ScaleMark old) => false;
}

void _paintMark(Canvas canvas, Path path, double width) {
  canvas.drawPath(path, Paint()
    ..color = Colors.black.withValues(alpha: 0.7)
    ..style = PaintingStyle.stroke
    ..strokeWidth = width + 3
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5));
  canvas.drawPath(path, Paint()
    ..color = Colors.white
    ..style = PaintingStyle.stroke
    ..strokeWidth = width);
}
