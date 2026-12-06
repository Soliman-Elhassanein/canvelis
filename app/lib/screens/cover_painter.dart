import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../src/rust/api.dart' as core;

/// Metadata for one of the seven built-in procedural notebook covers.
class BuiltInCoverMeta {
  const BuiltInCoverMeta({
    required this.id,
    required this.name,
    required this.primary,
    required this.accent,
    required this.darkText,
  });

  final int id;
  final String name;
  final ui.Color primary;
  final ui.Color accent;
  final bool darkText;
}

const List<BuiltInCoverMeta> builtInCovers = [
  BuiltInCoverMeta(
    id: 0,
    name: 'Canvas Linen',
    primary: ui.Color(0xFFEDE8DF),
    accent: ui.Color(0xFFC5B9A5),
    darkText: true,
  ),
  BuiltInCoverMeta(
    id: 1,
    name: 'Midnight Cloth',
    primary: ui.Color(0xFF1F2A44),
    accent: ui.Color(0xFF3E5689),
    darkText: false,
  ),
  BuiltInCoverMeta(
    id: 2,
    name: 'Sage Kraft',
    primary: ui.Color(0xFF5B7364),
    accent: ui.Color(0xFF3E5346),
    darkText: false,
  ),
  BuiltInCoverMeta(
    id: 3,
    name: 'Terracotta Folio',
    primary: ui.Color(0xFFB55D47),
    accent: ui.Color(0xFF8C3E2B),
    darkText: false,
  ),
  BuiltInCoverMeta(
    id: 4,
    name: 'Sky Blueprint',
    primary: ui.Color(0xFF2E5C9A),
    accent: ui.Color(0xFF93C5FD),
    darkText: false,
  ),
  BuiltInCoverMeta(
    id: 5,
    name: 'Charcoal Grid',
    primary: ui.Color(0xFF282C34),
    accent: ui.Color(0xFF475569),
    darkText: false,
  ),
  BuiltInCoverMeta(
    id: 6,
    name: 'Sandstone Minimal',
    primary: ui.Color(0xFFE7D8C3),
    accent: ui.Color(0xFF9C7A54),
    darkText: true,
  ),
];

/// Returns cover metadata clamped into the built-in range.
BuiltInCoverMeta coverMetaForId(int? id) {
  if (id == null || id < 0 || id >= builtInCovers.length) {
    return builtInCovers.first;
  }
  return builtInCovers[id];
}

/// Paints a notebook cover (imported image or procedural design) inside [rect].
void paintCover(
  ui.Canvas canvas,
  ui.Rect rect,
  core.CoverSpecOut cover, {
  String? title,
  ui.Image? coverImage,
}) {
  if (!cover.hasCover || rect.isEmpty) return;
  canvas.save();
  canvas.clipRect(rect);

  if (coverImage != null) {
    final imageSize = Size(coverImage.width.toDouble(), coverImage.height.toDouble());
    final fitted = applyBoxFit(BoxFit.cover, imageSize, rect.size);
    final src = Alignment.center.inscribe(fitted.source, Offset.zero & imageSize);
    final dst = Alignment.center.inscribe(fitted.destination, rect);
    canvas.drawImageRect(
      coverImage,
      src,
      dst,
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
  } else {
    final meta = coverMetaForId(cover.builtInDesign);
    final id = meta.id;
    canvas.drawRect(rect, ui.Paint()..color = meta.primary);

    final spineW = (rect.width * 0.08).clamp(4.0, 18.0);
    canvas.drawRect(
      ui.Rect.fromLTWH(rect.left, rect.top, spineW, rect.height),
      ui.Paint()..color = const ui.Color(0x26000000),
    );
    canvas.drawLine(
      ui.Offset(rect.left + spineW, rect.top),
      ui.Offset(rect.left + spineW, rect.bottom),
      ui.Paint()
        ..color = meta.accent.withValues(alpha: 0.45)
        ..strokeWidth = 1.0,
    );

    if (id == 0 || id == 1 || id == 2 || id == 3) {
      final weave = ui.Paint()
        ..color = meta.accent.withValues(alpha: id == 0 ? 0.25 : 0.22)
        ..strokeWidth = 0.8;
      final step = (rect.height / 18.0).clamp(5.0, 12.0);
      for (var y = rect.top + step; y < rect.bottom; y += step) {
        canvas.drawLine(ui.Offset(rect.left + spineW, y), ui.Offset(rect.right, y), weave);
      }
      if (id == 1 || id == 3) {
        final inset = (rect.width * 0.14).clamp(8.0, 24.0);
        canvas.drawRRect(
          ui.RRect.fromRectAndRadius(
            ui.Rect.fromLTRB(
              rect.left + spineW + inset * 0.6,
              rect.top + inset,
              rect.right - inset,
              rect.bottom - inset,
            ),
            const ui.Radius.circular(4),
          ),
          ui.Paint()
            ..color = meta.accent.withValues(alpha: 0.5)
            ..style = ui.PaintingStyle.stroke
            ..strokeWidth = 1.2,
        );
      }
    } else if (id == 4 || id == 5) {
      final step = (rect.width / 8.0).clamp(6.0, 18.0);
      final gridPaint = ui.Paint()
        ..color = meta.accent.withValues(alpha: id == 4 ? 0.28 : 0.35)
        ..strokeWidth = 0.8;
      for (var x = rect.left + spineW + step; x < rect.right; x += step) {
        canvas.drawLine(ui.Offset(x, rect.top), ui.Offset(x, rect.bottom), gridPaint);
      }
      for (var y = rect.top + step; y < rect.bottom; y += step) {
        canvas.drawLine(ui.Offset(rect.left + spineW, y), ui.Offset(rect.right, y), gridPaint);
      }
    } else {
      final ribbonY = rect.top + rect.height * 0.22;
      canvas.drawRect(
        ui.Rect.fromLTWH(rect.left + spineW, ribbonY, rect.width - spineW, (rect.height * 0.04).clamp(2.0, 8.0)),
        ui.Paint()..color = meta.accent.withValues(alpha: 0.55),
      );
    }
  }

  final cleanTitle = title?.trim() ?? '';
  if (cover.showTitle && cleanTitle.isNotEmpty && rect.width >= 36) {
    final labelW = rect.width * 0.68;
    final labelH = (rect.height * 0.20).clamp(14.0, 44.0);
    final labelRect = ui.RRect.fromRectAndRadius(
      ui.Rect.fromCenter(
        center: ui.Offset(rect.left + rect.width * 0.54, rect.top + rect.height * 0.34),
        width: labelW,
        height: labelH,
      ),
      const ui.Radius.circular(4),
    );
    canvas.drawRRect(labelRect, ui.Paint()..color = const ui.Color(0xF2FFFFFF));
    canvas.drawRRect(
      labelRect,
      ui.Paint()
        ..color = const ui.Color(0xFFD5DAE2)
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 1.0,
    );
    final fontSize = (labelH * 0.42).clamp(6.0, 14.0);
    final tp = TextPainter(
      text: TextSpan(
        text: cleanTitle,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          color: const Color(0xFF1D1D1F),
        ),
      ),
      maxLines: 1,
      ellipsis: '...',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: labelW - 8);
    tp.paint(
      canvas,
      ui.Offset(
        labelRect.outerRect.center.dx - tp.width / 2,
        labelRect.outerRect.center.dy - tp.height / 2,
      ),
    );
  }

  canvas.restore();
}

/// Thumbnail widget displaying a built-in or imported image cover.
class CoverPreviewCard extends StatelessWidget {
  const CoverPreviewCard({
    super.key,
    required this.cover,
    this.title,
    this.coverImage,
  });

  final core.CoverSpecOut cover;
  final String? title;
  final ui.Image? coverImage;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _CoverPreviewPainter(cover: cover, title: title, coverImage: coverImage),
      child: const SizedBox.expand(),
    );
  }
}

class _CoverPreviewPainter extends CustomPainter {
  const _CoverPreviewPainter({
    required this.cover,
    required this.title,
    required this.coverImage,
  });

  final core.CoverSpecOut cover;
  final String? title;
  final ui.Image? coverImage;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    paintCover(
      canvas,
      Offset.zero & size,
      cover,
      title: title,
      coverImage: coverImage,
    );
  }

  @override
  bool shouldRepaint(_CoverPreviewPainter oldDelegate) =>
      oldDelegate.cover != cover ||
      oldDelegate.title != title ||
      oldDelegate.coverImage != coverImage;
}
