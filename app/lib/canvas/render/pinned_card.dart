import 'dart:math' as math;
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, EmbedKind, FrameOut, PageFrameOut;
import '../../theme/brand.dart' show BrandTokens, pillRadius;
import 'vello_compose.dart' show VelloCanvas;

const embedBarHeight = 49.0;
double pageZoomOf(double shown, double pageWidth) {
  final zoom = shown / pageWidth;
  return (zoom - 1).abs() < 1e-9 ? 1 : zoom;
}

bool fitsVisualViewport(Image image, Size viewport, {double? scale}) {
  final width = viewport.width.round();
  final height = viewport.height.round();
  if (scale != null) {
    return (image.width - width * scale).abs() <= 1 && (image.height - height * scale).abs() <= 1;
  }
  return (image.width * height - image.height * width).abs() <= width + height;
}

void paintVisualFrame(Canvas canvas, Image image, Rect rect) {
  final source = Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
  canvas.drawImageRect(image, source, rect, Paint()..filterQuality = FilterQuality.low);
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

class ReplayCards {
  PageFrameOut? activeDesk, activePage;
  final above = <int, List<EmbedFrame>>{};
  final raised = <int>{};
  final desk = <BigInt, List<(int, EmbedFrame)>>{};

  ReplayCards(FrameOut frame) {
    final groups = frame.replay;
    if (groups == null || groups.isEmpty) return;
    void collect(BigInt page, List<EmbedFrame> cards, Rect? sheet) {
      if (cards.isEmpty) return;
      for (final (index, card) in cards.indexed) {
        if (sheet != null && sheet.expandToInclude(card.pictureRect) != sheet) {
          (desk[page] ??= []).add((index, card));
        }
        if (card.inkFrom == null || !(card.text || card.mindMap || card.kind == EmbedKind.image && card.seeThrough)) continue;
        for (final group in groups.reversed) {
          if (group.page != page || (group.cardsBelow ?? cards.length) > index) continue;
          (above[group.index] ??= []).add(card);
          raised.add(card.id);
          break;
        }
      }
    }
    collect(BigInt.zero, frame.pinnedEmbeds, null);
    var replayDesk = false;
    for (final page in frame.pages) {
      replayDesk = replayDesk || groups.any((group) => group.page == page.pageId);
      if (!replayDesk) continue;
      if (page.activeTransform != null) {
        if (page.hasOverflow) activeDesk = page;
        if (groups.any((group) => group.page == page.pageId)) activePage = page;
      }
      if (page.pinnedEmbeds.isEmpty) continue;
      final [left, top, right, bottom] = page.rectScreen;
      collect(page.pageId, page.pinnedEmbeds, page.hasOverflow ? Rect.fromLTRB(left, top, right, bottom) : null);
    }
  }
}

extension PinnedInFrame on FrameOut {
  List<EmbedFrame> get pinned => [...pinnedEmbeds, for (final page in pages) ...page.pinnedEmbeds];
}

extension PinnedCard on EmbedFrame {
  bool get text => kind == EmbedKind.text;
  bool get mindMap => kind == EmbedKind.mindMap;
  bool get page => kind == EmbedKind.page;

  Rect get pictureRect => Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);

  double get pageZoom => pageZoomOf(rect[2], pageWidth);

  RRect get card => RRect.fromRectAndRadius(pictureRect, pillRadius);
}
