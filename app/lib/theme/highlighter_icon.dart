import 'package:flutter/material.dart';

class HighlighterIcon extends StatelessWidget {
  const HighlighterIcon({super.key});

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size.square(24),
    painter: _HighlighterPainter(IconTheme.of(context).color!),
  );

  static void draw(Canvas canvas, Color color) {
    final barrel = Path()
      ..moveTo(6, 11)
      ..lineTo(15, 2)
      ..lineTo(22, 9)
      ..lineTo(13, 18)
      ..lineTo(9, 17)
      ..lineTo(6, 14)
      ..close()
      ..moveTo(6, 11)
      ..lineTo(13, 18);
    canvas.drawPath(barrel, Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.8);
    final nib = Path()
      ..moveTo(6, 13.5)
      ..lineTo(9.5, 17)
      ..lineTo(8, 18.5)
      ..lineTo(2, 18.5)
      ..close();
    final ink = Paint()..color = color;
    canvas.drawPath(nib, ink);
    canvas.drawRect(const Rect.fromLTWH(2, 20, 20, 3), ink);
  }
}

class _HighlighterPainter extends CustomPainter {
  const _HighlighterPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    HighlighterIcon.draw(canvas, color);
  }

  @override
  bool shouldRepaint(_HighlighterPainter old) => old.color != color;
}
