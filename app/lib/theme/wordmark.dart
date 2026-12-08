import 'package:flutter/widgets.dart';

import 'brand.dart';

/// The word "Canvelis" in Instrument Serif with a pen-tip red dot over the i. It's drawn with a
/// dotless i plus a painted dot, so screen readers and copying still get "Canvelis".
class Wordmark extends StatelessWidget {
  const Wordmark({super.key, this.size = 32, this.color});

  final double size;

  /// The letter color; ink (or paper in dark mode) by default.
  final Color? color;

  static const _before = 'Canvel';
  static const _dotlessI = 'ı';
  static const _after = 's';

  // Shared with brand/tools/wordmark.py so the app and the SVG put the dot in the same place.
  static const _dotCenterEm = 0.655;
  static const _dotDiameterEm = 0.15;
  static const _dotlessGlyphCenter = 113.5 / 223;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final style = TextStyle(
      fontFamily: 'InstrumentSerif',
      fontSize: size,
      height: 1.1,
      letterSpacing: -0.01 * size,
      color: color ?? t.ink,
    );
    final painter = TextPainter(
      text: TextSpan(text: '$_before$_dotlessI$_after', style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    final boxes = painter.getBoxesForSelection(
      const TextSelection(baseOffset: _before.length, extentOffset: _before.length + 1),
    );
    final glyph = boxes.isEmpty ? Rect.zero : boxes.first.toRect();
    final baseline = painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final dotSize = size * _dotDiameterEm;
    final width = painter.width;
    final height = painter.height;
    painter.dispose();
    return Semantics(
      label: 'Canvelis',
      excludeSemantics: true,
      child: SizedBox(
        width: width,
        height: height,
        child: Stack(clipBehavior: Clip.none, children: [
          Text.rich(TextSpan(text: '$_before$_dotlessI$_after', style: style), textDirection: TextDirection.ltr),
          Positioned(
            left: glyph.left + glyph.width * _dotlessGlyphCenter - dotSize / 2,
            top: baseline - size * _dotCenterEm - dotSize / 2,
            child: Container(
              width: dotSize,
              height: dotSize,
              decoration: BoxDecoration(color: t.penTip, shape: BoxShape.circle),
            ),
          ),
        ]),
      ),
    );
  }
}
