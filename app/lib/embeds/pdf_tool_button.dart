import 'package:flutter/material.dart';

import '../settings.dart' show PdfTool;
import '../theme/brand.dart';
import 'pdf_row_menu.dart';
import 'pdf_search_bar.dart';

typedef PdfToolChoice = ({PdfTool tool, ValueChanged<PdfTool> choose});

class PdfToolButton extends StatelessWidget {
  const PdfToolButton({super.key, required this.choice});

  final PdfToolChoice choice;

  static String _nameOf(PdfTool tool) => switch (tool) {
    PdfTool.select => 'Select text',
    PdfTool.canvas => 'Same tool as the canvas',
    _ => tool.label,
  };

  static Widget _pictureOf(PdfTool tool) => switch (tool) {
    PdfTool.select => const _IBeamIcon(),
    PdfTool.pen => const Icon(Icons.edit),
    PdfTool.highlighter => const Icon(Icons.border_color),
    PdfTool.eraser => const Icon(Icons.auto_fix_normal),
    PdfTool.canvas => const Icon(Icons.link),
  };

  @override
  Widget build(BuildContext context) => PdfRowMenu(
    button: (toggle, {required open}) => PdfHeaderButton.picture(
      Row(mainAxisSize: MainAxisSize.min, children: [_pictureOf(choice.tool), const Icon(Icons.arrow_drop_down, size: 20)]),
      'Tool for this PDF: ${_nameOf(choice.tool)}',
      toggle,
      key: const ValueKey('pdf-tool'),
      width: 56,
      selected: open,
    ),
    choices: (close) => [
      for (final tool in PdfTool.values) ...[
        if (tool == PdfTool.canvas)
          Container(width: 1, height: 26, margin: const EdgeInsets.symmetric(horizontal: 4), color: BrandTokens.of(context).line),
        PdfHeaderButton.picture(
          _pictureOf(tool),
          _nameOf(tool),
          () {
            close();
            choice.choose(tool);
          },
          selected: tool == choice.tool,
          lit: tool == choice.tool,
        ),
      ],
    ],
  );
}

class _IBeamIcon extends StatelessWidget {
  const _IBeamIcon();

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size.square(24),
    painter: _IBeamPainter(IconTheme.of(context).color!),
  );
}

class _IBeamPainter extends CustomPainter {
  const _IBeamPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final beam = Path()
      ..moveTo(8, 3)
      ..cubicTo(10.5, 3, 12, 4, 12, 5.5)
      ..cubicTo(12, 4, 13.5, 3, 16, 3)
      ..moveTo(8, 21)
      ..cubicTo(10.5, 21, 12, 20, 12, 18.5)
      ..cubicTo(12, 20, 13.5, 21, 16, 21)
      ..moveTo(12, 5.5)
      ..lineTo(12, 18.5)
      ..moveTo(9.5, 12)
      ..lineTo(14.5, 12);
    canvas.drawPath(beam, Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round);
  }

  @override
  bool shouldRepaint(_IBeamPainter old) => old.color != color;
}
