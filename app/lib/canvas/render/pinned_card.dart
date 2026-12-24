import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, FrameOut;
import '../../theme/brand.dart' show embedRadius, embedShadows;
import 'vello_compose.dart' show VelloCanvas;

const embedBarHeight = 49.0;
const _smallestBar = 24.0;
const _imageWithFullBar = 340.0;

double imageBarZoom(double width) => math.min(1, width / _imageWithFullBar);

Rect? embedBar(Rect picture, double zoom, Size screen) {
  final height = embedBarHeight * zoom;
  if (height < _smallestBar || height > screen.height / 2) return null;
  return Rect.fromLTWH(picture.left, picture.top - height, picture.width, height);
}

double pageZoomOf(double shown, double pageWidth) {
  final zoom = shown / pageWidth;
  return (zoom - 1).abs() < 1e-9 ? 1 : zoom;
}

Rect pinnedOnPixels(Rect rect, double ratio) =>
    Offset((rect.left * ratio).roundToDouble() / ratio, (rect.top * ratio).roundToDouble() / ratio) & rect.size;

RRect embedCard(Rect whole) => RRect.fromRectAndRadius(whole, Radius.circular(math.min(embedRadius, whole.shortestSide / 8)));

void paintCardShadow(Canvas canvas, RRect card, Size viewport) {
  final screen = Offset.zero & viewport;
  final seen = embedShadows.map((shadow) => card.outerRect.shift(shadow.offset).inflate(shadow.spreadRadius + 3 * shadow.blurSigma))
      .reduce((a, b) => a.expandToInclude(b));
  if (!seen.overlaps(screen)) return;
  final near = screen.inflate(_beyondScreen);
  final shown = RRect.fromRectAndRadius(card.outerRect.intersect(near), card.tlRadius);
  if (canvas is VelloCanvas) {
    for (final shadow in embedShadows) {
      canvas.drawCardShadow(shown, shadow);
    }
    return;
  }
  canvas
    ..save()
    ..clipPath(Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(near.inflate(1))
      ..addRRect(shown));
  for (final shadow in embedShadows) {
    canvas.drawRRect(shown.inflate(shadow.spreadRadius).shift(shadow.offset), shadow.toPaint());
  }
  canvas.restore();
}

const _beyondScreen = 100.0;

extension PinnedInFrame on FrameOut {
  List<EmbedFrame> get pinned => [...pinnedEmbeds, for (final page in pages) ...page.pinnedEmbeds];
}

extension PinnedCard on EmbedFrame {
  Rect get pictureRect => Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);

  double get pageZoom => switch (pageWidth) {
    final width? => pageZoomOf(rect[2], width),
    null => imageBarZoom(rect[2]),
  };

  Rect? bar(Size viewport) => embedBar(pictureRect, pageZoom, viewport);

  RRect card(Size viewport) => embedCard(bar(viewport)?.expandToInclude(pictureRect) ?? pictureRect);
}
