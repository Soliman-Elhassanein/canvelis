import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, EmbedKind, FrameOut;
import '../../theme/brand.dart' show embedRadius, embedShadows;
import 'vello_compose.dart' show VelloCanvas;

const embedBarHeight = 49.0;
const pinnedUseWidth = 80.0;
const _smallestBar = 24.0;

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
  final seen = card.outerRect.inflate(cardShadowReach);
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

final cardShadowReach = embedShadows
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

final _barHeightLimits = Expando<double>();

extension PinnedCard on EmbedFrame {
  bool get text => kind == EmbedKind.text;

  Rect get pictureRect => Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);

  double get pageZoom => pageZoomOf(rect[2], pageWidth);

  set barHeightLimit(double height) => _barHeightLimits[this] = height;

  Rect? bar(Size viewport, {bool inUse = false}) {
    final picture = pictureRect;
    final minimum = kind == EmbedKind.pdf && !fullLength ? pinnedUseWidth : text ? _smallestBar : 56.0;
    if (!text && !inUse && (picture.width < minimum || picture.height < embedBarHeight)) return null;
    final limit = text || fullLength
        ? _barHeightLimits[this] ?? (text ? embedBarHeight : picture.width / 8)
        : picture.height / 4;
    final layoutWidth = kind == EmbedKind.pdf && !fullLength ? 4 * pinnedUseWidth : minimum;
    final height = math.min(limit, embedBarHeight * math.min(1.0, picture.width / layoutWidth));
    if (height <= 0) return null;
    return Rect.fromLTWH(picture.left, picture.top - height, picture.width, height);
  }

  RRect card(Size viewport, {bool inUse = false}) => embedCard(bar(viewport, inUse: inUse)?.expandToInclude(pictureRect) ?? pictureRect);
}
