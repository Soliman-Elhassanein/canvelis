import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame;
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'pdf_panel.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';
import 'pdf_window.dart';

class PdfColumn extends StatelessWidget {
  const PdfColumn({super.key, required this.embed, required this.viewport, required this.reading, required this.title,
      required this.collapse, required this.corner, required this.decorate});

  final Widget Function(Rect bar, Widget child) decorate;
  final EmbedFrame embed;
  final Size viewport;
  final PdfReading reading;
  final EmbedTitle title;
  final VoidCallback collapse;
  final Widget Function(Rect first) corner;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([reading.chrome, reading.pdf, reading]),
    builder: (context, _) {
      final rect = embed.pictureRect;
      final top = embed.bar(viewport);
      final side = top != null && top.center.dy < 0;
      final layout = reading.scroll?.layout;
      const sideSize = Size(48, 4 * 48 + 2);
      final pageHeight = layout == null || layout.pages.isEmpty ? rect.width : layout.shortestPageHeight * rect.width;
      final scale = math.min(1.0, math.min(pageHeight / (3 * sideSize.height), rect.width * PdfLayout.pageWidth / (8 * sideSize.width)));
      final size = sideSize * scale;
      final over = rect.left < size.width;
      final x = over ? math.max(0.0, rect.left - 41 * scale) : rect.left - size.width;
      final y = math.min(((64 + viewport.height - 74 - size.height) / 2).roundToDouble(), rect.bottom - size.height);
      final bar = side ? Offset(x, y) & size : top;
      final t = BrandTokens.of(context);
      final first = layout == null || layout.pages.isEmpty
          ? null
          : Rect.fromLTWH(rect.left, rect.top, rect.width, layout.slotHeight(0) * rect.width);
      return TapRegion(
        groupId: pinnedEmbedGroup,
        child: Stack(children: [
          if (bar != null && inWindow(bar, viewport))
            Positioned.fromRect(
              key: ValueKey('pdf-${side ? 'side' : 'top'}-${embed.id}'),
              rect: bar,
              child: side
                  ? FittedBox(child: SizedBox.fromSize(size: sideSize, child: _side(t, over)))
                  : decorate(bar, scaledEmbedBar(bar, _top(t, bar.width * embedBarHeight / bar.height))),
            ),
          if (first != null && inWindow(EmbedCornerMark.areaOf(EmbedCorner.lowerRight, first), viewport)) corner(first),
          if (bar != null && reading.panelOpen && layout != null && inWindow(bar, viewport))
            _panel(t, bar, side),
        ]),
      );
    },
  );

  Widget _contents() => PdfHeaderButton(Icons.toc, reading.panelOpen ? 'Hide contents and marks' : 'Contents and marks',
      reading.scroll == null ? null : () => reading.panelOpen = !reading.panelOpen, selected: reading.panelOpen);

  Widget _page(bool side) => PdfPageButton(reading: reading, short: side || embed.pictureRect.width < 480,
      total: reading.pdf.contents?.book.pageCount ?? 0, side: side);

  Widget _search() => PdfHeaderButton(Icons.search, 'Search', reading.scroll == null ? null : reading.find);

  Widget _back() => PdfHeaderButton(Icons.unfold_less, 'Back to window', collapse);

  Widget _top(BrandTokens t, double width) => Material(
    color: t.surface,
    borderRadius: const BorderRadius.vertical(top: Radius.circular(embedRadius)),
    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      if (width >= 340) _contents(),
      if (width >= 220) Expanded(child: title),
      if (width >= 340) _page(false),
      if (width >= 98) _search(),
      if (width >= 56) _back(),
    ]),
  );

  Widget _side(BrandTokens t, bool over) {
    const radius = Radius.circular(12);
    return Stack(children: [
      Positioned.fill(right: over ? 7 : 0, child: DecoratedBox(decoration: BoxDecoration(
        color: t.surface,
        borderRadius: over ? BorderRadius.horizontal(right: radius) : BorderRadius.horizontal(left: radius),
        border: Border.all(color: t.line),
        boxShadow: embedShadows,
      ))),
      Material(type: MaterialType.transparency, child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        _contents(), SizedBox(width: 48, height: 48, child: _page(true)), _search(), _back(),
      ])),
    ]);
  }

  Widget _panel(BrandTokens t, Rect bar, bool side) {
    final phone = viewport.width < 600;
    final inset = phone && reading.finder != null ? 122.0 : 66.0;
    final beside = bar.left >= 264 ? bar.left - 256 : bar.right + 6;
    final left = side ? beside : phone ? 8.0 : bar.left.clamp(8.0, viewport.width - 260);
    final width = math.min(phone ? viewport.width : 250.0, viewport.width - left - 8);
    final height = math.min(side ? 520.0 : phone ? 440.0 : 460.0, viewport.height - (side ? inset : bar.bottom + 6) - 78);
    if (width <= 0 || height < 100) return const SizedBox.shrink();
    final top = side ? (bar.center.dy - height / 2).clamp(inset, math.max(inset, viewport.height - 78 - height)).toDouble() : bar.bottom + 6;
    return Positioned(left: left, top: top, width: width, height: height, child: Material(
      color: t.surface, elevation: 5, borderRadius: BorderRadius.circular(embedRadius), clipBehavior: Clip.antiAlias,
      child: PdfPanel(reading: reading, onPicked: () => reading.panelOpen = false),
    ));
  }
}
