import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, FrameOut;
import '../../theme/brand.dart' show embedRadius;

const websiteBarHeight = 49.0;
const _smallestBar = 24.0;

extension PinnedInFrame on FrameOut {
  List<EmbedFrame> get pinned => [...pinnedEmbeds, for (final page in pages) ...page.pinnedEmbeds];
}

extension PinnedCard on EmbedFrame {
  Rect get pictureRect => Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);

  double get pageZoom => rect[2] / pageWidth!;

  Rect? bar(Size viewport) {
    if (pageWidth == null) return null;
    final height = websiteBarHeight * pageZoom;
    if (height < _smallestBar || height > viewport.height / 2) return null;
    return Rect.fromLTWH(rect[0], rect[1] - height, rect[2], height);
  }

  RRect card(Size viewport) {
    final whole = bar(viewport)?.expandToInclude(pictureRect) ?? pictureRect;
    return RRect.fromRectAndRadius(whole, Radius.circular(math.min(embedRadius, whole.shortestSide / 8)));
  }
}
