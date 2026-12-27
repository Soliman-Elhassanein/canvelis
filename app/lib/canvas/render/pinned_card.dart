import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, EmbedKind, FrameOut;
import '../../theme/brand.dart' show BrandTokens, pillRadius;
import 'vello_compose.dart' show VelloCanvas;

const embedBarHeight = 49.0;
double pageZoomOf(double shown, double pageWidth) {
  final zoom = shown / pageWidth;
  return (zoom - 1).abs() < 1e-9 ? 1 : zoom;
}

Rect pinnedOnPixels(Rect rect, double ratio) =>
    Offset((rect.left * ratio).roundToDouble() / ratio, (rect.top * ratio).roundToDouble() / ratio) & rect.size;

void paintCardShadow(Canvas canvas, RRect card, Size viewport, BrandTokens theme) {
  final screen = Offset.zero & viewport;
  final seen = card.outerRect.inflate(cardShadowReach);
  if (!seen.overlaps(screen)) return;
  final near = screen.inflate(_beyondScreen);
  final shown = RRect.fromRectAndRadius(card.outerRect.intersect(near), card.tlRadius);
  if (canvas is VelloCanvas) {
    for (final shadow in theme.pillShadows) {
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
  for (final shadow in theme.pillShadows) {
    canvas.drawRRect(shown.inflate(shadow.spreadRadius).shift(shadow.offset), shadow.toPaint());
  }
  canvas.restore();
}

final cardShadowReach = BrandTokens.light.pillShadows
    .map((shadow) => shadow.offset.distance + shadow.spreadRadius + 3 * shadow.blurSigma)
    .reduce(math.max);

void clipOutCards(Canvas canvas, List<RRect> cards, Size viewport) {
  for (final card in cards) {
    canvas.clipPath(Path()
      ..fillType = PathFillType.evenOdd
      ..addRect((Offset.zero & viewport).expandToInclude(card.outerRect).inflate(1))
      ..addRRect(card));
  }
}

const _beyondScreen = 100.0;

extension PinnedInFrame on FrameOut {
  List<EmbedFrame> get pinned => [...pinnedEmbeds, for (final page in pages) ...page.pinnedEmbeds];
}

extension PinnedCard on EmbedFrame {
  bool get text => kind == EmbedKind.text;
  bool get page => kind == EmbedKind.page;

  Rect get pictureRect => Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);

  double get pageZoom => pageZoomOf(rect[2], pageWidth);

  RRect get card => RRect.fromRectAndRadius(pictureRect, pillRadius);
}
