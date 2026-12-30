import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;

const highlighterStrength = 0.42;

ui.Color highlighterInk(int color) {
  int mix(int shift) => (255 - (255 - ((color >> shift) & 0xff)) * highlighterStrength).round();
  return ui.Color.fromARGB(255, mix(16), mix(8), mix(0));
}

int? translucentHighlighter(int color, {required bool darkPaper, required HighlighterOverlap overlap, bool vectorExport = false}) {
  final rgb = color & 0xffffff;
  if (!darkPaper && rgb != 0xffffff) return null;
  final strength = overlap == HighlighterOverlap.blend ? 96 : 112;
  final alpha = vectorExport && rgb != 0xffffff ? strength : ((color >>> 24) * strength / 255).round();
  return alpha << 24 | rgb;
}

(int, ui.BlendMode) inkPaint(
  int color, {
  required bool highlighter,
  required bool darkPaper,
  required HighlighterOverlap overlap,
}) {
  if (!highlighter) return (color, ui.BlendMode.srcOver);
  final ink = translucentHighlighter(color, darkPaper: darkPaper, overlap: overlap);
  if (ink != null) return (ink, ui.BlendMode.srcOver);
  final blend = overlap == HighlighterOverlap.blend ? ui.BlendMode.darken : ui.BlendMode.multiply;
  return (highlighterInk(color).toARGB32(), blend);
}
