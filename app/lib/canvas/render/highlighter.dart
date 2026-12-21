import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;

const highlighterStrength = 0.42;

ui.Color highlighterInk(int color) {
  int mix(int shift) => (255 - (255 - ((color >> shift) & 0xff)) * highlighterStrength).round();
  return ui.Color.fromARGB(255, mix(16), mix(8), mix(0));
}

int darkPaperHighlighterAlpha(HighlighterOverlap overlap) => overlap == HighlighterOverlap.blend ? 96 : 112;

(int, ui.BlendMode) inkPaint(
  int color, {
  required bool highlighter,
  required bool darkPaper,
  required HighlighterOverlap overlap,
}) {
  if (!highlighter) return (color, ui.BlendMode.srcOver);
  if (darkPaper) {
    final alpha = ((color >>> 24) * darkPaperHighlighterAlpha(overlap) / 255).round();
    return (alpha << 24 | (color & 0xffffff), ui.BlendMode.srcOver);
  }
  final blend = overlap == HighlighterOverlap.blend ? ui.BlendMode.darken : ui.BlendMode.multiply;
  return (highlighterInk(color).toARGB32(), blend);
}
