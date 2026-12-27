import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'pdf_comments.dart';
import 'pdf_panel.dart';
import 'pdf_reading.dart';

class PdfColumn extends StatelessWidget {
  const PdfColumn({super.key, required this.rect, required this.pillTop, required this.viewport, required this.reading, required this.controls});

  final Rect rect;
  final double? pillTop;
  final Size viewport;
  final PdfReading reading;
  final Widget Function(Rect? first, double? top) controls;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([reading.chrome, reading.pdf, reading]),
    builder: (context, _) {
      final layout = reading.scroll?.layout;
      final first = layout == null || layout.pages.isEmpty
          ? null
          : Rect.fromLTWH(rect.left, rect.top, rect.width, layout.slotHeight(0) * rect.width);
      final phone = viewport.width < 600;
      final left = phone ? 8.0 : rect.left.clamp(8.0, viewport.width - 258);
      final start = pillTop;
      final bar = start != null && first != null && first.bottom > start - 24 && first.bottom < start + 72
          ? first.bottom + 24 : start;
      final top = math.max(math.max(66.0, bar == null ? 0.0 : bar + 48) + (phone && reading.finder != null ? 56 : 0), rect.top + 6);
      final height = math.min(phone ? 440.0 : 460.0, viewport.height - top - 78);
      return TapRegion(
        groupId: pinnedEmbedGroup,
        child: MetaData(metaData: reading, child: Stack(children: [
          if (reading.columnView case final view?)
            Positioned.fromRect(rect: view, child: PdfCommentPins(
              comments: commentsOn(reading),
              open: (entry) => reading.marking.openComment(entry.spot.index, entry.mark, inCanvas: entry.inCanvas),
            )),
          controls(first, bar),
          if (reading.panelOpen && first != null && height >= 100)
            Positioned(left: left, top: top, width: phone ? viewport.width - 16 : 250, height: height, child: Material(
              color: BrandTokens.of(context).surface, elevation: 5, borderRadius: BorderRadius.circular(embedRadius), clipBehavior: Clip.antiAlias,
              child: PdfPanel(reading: reading, onPicked: () => reading.panelOpen = false),
            )),
        ])),
      );
    },
  );
}
