import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;

const highlighterStrength = 0.42;

ui.Color highlighterInk(int color) {
  int mix(int shift) => (255 - (255 - ((color >> shift) & 0xff)) * highlighterStrength).round();
  return ui.Color.fromARGB(255, mix(16), mix(8), mix(0));
}

int darkPaperHighlighterAlpha(HighlighterOverlap overlap) => overlap == HighlighterOverlap.blend ? 96 : 112;
