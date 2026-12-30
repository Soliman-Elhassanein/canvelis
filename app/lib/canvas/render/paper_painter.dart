import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'page_templates.dart';
import '../../settings.dart' show PaperPalette;
import '../../src/rust/api.dart' as core;
import '../../src/rust/scene.dart' show InfinitePatternFrame;

ui.Color pageEdgeColor({required bool darkPaper}) =>
    darkPaper ? const ui.Color(0xFF3A4150) : const ui.Color(0xFFD5DAE2);

bool isDarkPaper(int argb) => ui.Color(argb).computeLuminance() < 0.35;

ui.Color paperRuleColor(core.PaperSpecOut spec, {required bool infinite}) {
  if (spec.pattern == core.PaperPattern.customPattern) return ui.Color(spec.lineColor);
  final dark = isDarkPaper(spec.paperColor);
  if (spec.pattern == core.PaperPattern.dotted) {
    if (infinite) return dark ? const ui.Color(0xFF5D677B) : const ui.Color(0xFF9AA6B8);
    return dark ? const ui.Color(0xFF535D70) : const ui.Color(0xFFB6C0CF);
  }
  if (infinite) return dark ? const ui.Color(0xFF424A5C) : const ui.Color(0xFFD5DCE6);
  return dark ? const ui.Color(0xFF394050) : const ui.Color(0xFFE1E6EF);
}

ui.Color _fadeColor(ui.Color color, double scaleAlpha) {
  final a = (color.a * scaleAlpha).clamp(0.0, 1.0);
  return color.withValues(alpha: a);
}

double _stepVisibility(double stepPx) {
  if (stepPx <= 1.8) return 0.0;
  if (stepPx >= 5.0) return 1.0;
  return (stepPx - 1.8) / 3.2;
}

void paintPagePaper(
  ui.Canvas canvas,
  ui.Rect pageRect,
  core.PaperSpecOut spec, {
  required double pageWidthMm,
  required double pageHeightMm,
  ui.Image? backgroundImage,
  ui.Rect? cullRect,
}) {
  if (pageRect.isEmpty) return;
  canvas.save();
  canvas.clipRect(pageRect);
  canvas.drawRect(pageRect, ui.Paint()..color = ui.Color(spec.paperColor));

  if (spec.pattern == core.PaperPattern.customImage) {
    if (backgroundImage != null) {
      final imageSize = Size(
        backgroundImage.width.toDouble(),
        backgroundImage.height.toDouble(),
      );
      final fitted = applyBoxFit(
        spec.imageCoverFit ? BoxFit.cover : BoxFit.contain,
        imageSize,
        pageRect.size,
      );
      final src = Alignment.center.inscribe(
        fitted.source,
        Offset.zero & imageSize,
      );
      final dst = Alignment.center.inscribe(
        fitted.destination,
        pageRect,
      );
      canvas.drawImageRect(
        backgroundImage,
        src,
        dst,
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
    }
    canvas.restore();
    return;
  }

  final visible = cullRect != null ? pageRect.intersect(cullRect) : pageRect;
  if (visible.isEmpty || spec.pattern == core.PaperPattern.blank) {
    canvas.restore();
    return;
  }

  final pxPerMm = pageWidthMm > 0 ? pageRect.width / pageWidthMm : pageRect.width / 210.0;
  final dark = isDarkPaper(spec.paperColor);
  final primaryRule = dark ? const ui.Color(0xFF424959) : const ui.Color(0xFFD6DCE6);
  final subtleRule = paperRuleColor(spec, infinite: false);
  final accentRule = dark ? const ui.Color(0xFFCF6679) : const ui.Color(0xFFE08B93);

  switch (spec.pattern) {
    case core.PaperPattern.blank:
    case core.PaperPattern.customImage:
      break;
    case core.PaperPattern.lined:
      _drawHorizontalRules(
        canvas,
        pageRect,
        visible,
        startY: pageRect.top + 18.0 * pxPerMm,
        endY: pageRect.bottom - 10.0 * pxPerMm,
        stepPx: 8.0 * pxPerMm,
        color: subtleRule,
      );
    case core.PaperPattern.grid:
      final stepPx = 5.0 * pxPerMm;
      _drawGridRules(canvas, pageRect, visible, stepPx: stepPx, color: subtleRule);
    case core.PaperPattern.dotted:
      final stepPx = 5.0 * pxPerMm;
      _drawDotGrid(
        canvas,
        pageRect,
        visible,
        stepPx: stepPx,
        pxPerMm: pxPerMm,
        color: subtleRule,
      );
    case core.PaperPattern.cornell:
      final headerPx = math.min(22.0 * pxPerMm, pageRect.height * 0.12);
      final footerPx = pageHeightMm > 90.0 ? math.min(42.0 * pxPerMm, pageRect.height * 0.20) : 0.0;
      final cuePx = math.min(58.0 * pxPerMm, pageRect.width * 0.28);
      final headerY = pageRect.top + headerPx;
      final footerY = pageRect.bottom - footerPx;
      final cueX = pageRect.left + cuePx;

      _drawHorizontalRules(
        canvas,
        pageRect,
        visible,
        startY: headerY + 8.0 * pxPerMm,
        endY: pageRect.bottom - 8.0 * pxPerMm,
        stepPx: 8.0 * pxPerMm,
        color: subtleRule,
        startX: cueX,
      );
      final dividerAlpha = _stepVisibility(6.0 * pxPerMm);
      if (dividerAlpha > 0.01) {
        final dividerPaint = ui.Paint()
          ..color = _fadeColor(primaryRule, dividerAlpha)
          ..strokeWidth = 1.25;
        canvas.drawLine(ui.Offset(pageRect.left, headerY), ui.Offset(pageRect.right, headerY), dividerPaint);
        if (footerPx > 0) {
          canvas.drawLine(ui.Offset(pageRect.left, footerY), ui.Offset(pageRect.right, footerY), dividerPaint);
        }
        canvas.drawLine(
          ui.Offset(cueX, headerY),
          ui.Offset(cueX, footerPx > 0 ? footerY : pageRect.bottom),
          ui.Paint()
            ..color = _fadeColor(accentRule, dividerAlpha)
            ..strokeWidth = 1.4,
        );
      }
    case core.PaperPattern.music:
      final marginX = math.min(12.0 * pxPerMm, pageRect.width * 0.08);
      final topMargin = 18.0 * pxPerMm;
      final lineGap = 2.2 * pxPerMm;
      final staffStep = 4 * lineGap + 16.0 * pxPerMm;
      final vis = _stepVisibility(lineGap);
      if (vis > 0.01 && staffStep > 1.0) {
        final paint = ui.Paint()
          ..color = _fadeColor(dark ? const ui.Color(0xFF4C5568) : const ui.Color(0xFFBFC7D5), vis)
          ..strokeWidth = 1.0;
        final left = pageRect.left + marginX;
        final right = pageRect.right - marginX;
        final firstStaff = math.max(0, ((visible.top - (pageRect.top + topMargin) - 4 * lineGap) / staffStep).floor());
        final lastStaff = ((visible.bottom - (pageRect.top + topMargin)) / staffStep).ceil();
        for (var s = firstStaff; s <= lastStaff; s++) {
          final baseY = pageRect.top + topMargin + s * staffStep;
          if (baseY + 4 * lineGap > pageRect.bottom - 10.0 * pxPerMm) break;
          for (var line = 0; line < 5; line++) {
            final y = baseY + line * lineGap;
            canvas.drawLine(ui.Offset(left, y), ui.Offset(right, y), paint);
          }
        }
      }
    case core.PaperPattern.customPattern:
      final spacingMm = spec.spacingMm.clamp(PaperPalette.minSpacingMm, PaperPalette.maxSpacingMm);
      final stepPx = spacingMm * pxPerMm;
      final ruleColor = ui.Color(spec.lineColor);
      switch (spec.basePattern) {
        case core.PaperPattern.lined:
          _drawHorizontalRules(
            canvas,
            pageRect,
            visible,
            startY: pageRect.top + stepPx,
            endY: pageRect.bottom - stepPx * 0.5,
            stepPx: stepPx,
            color: ruleColor,
          );
        case core.PaperPattern.dotted:
          _drawDotGrid(
            canvas,
            pageRect,
            visible,
            stepPx: stepPx,
            pxPerMm: pxPerMm,
            minDiameter: 1.4,
            color: ruleColor,
          );
        default:
          _drawGridRules(canvas, pageRect, visible, stepPx: stepPx, color: ruleColor);
      }
      if (spec.marginEnabled) {
        final marginPx = spec.marginMm.clamp(PaperPalette.minMarginMm, PaperPalette.maxMarginMm) * pxPerMm;
        final marginX = pageRect.left + marginPx;
        if (marginX < pageRect.right) {
          final vis = _stepVisibility(stepPx);
          if (vis > 0.01) {
            canvas.drawLine(
              ui.Offset(marginX, pageRect.top),
              ui.Offset(marginX, pageRect.bottom),
              ui.Paint()
                ..color = _fadeColor(accentRule, vis)
                ..strokeWidth = 1.35,
            );
          }
        }
      }
    default:
      paintPageTemplate(canvas, pageRect, visible, spec.pattern, pxPerMm, dark);
  }

  canvas.restore();
}

void _drawHorizontalRules(
  ui.Canvas canvas,
  ui.Rect pageRect,
  ui.Rect visible, {
  required double startY,
  required double endY,
  required double stepPx,
  required ui.Color color,
  double? startX,
}) {
  final vis = _stepVisibility(stepPx);
  if (vis <= 0.01 || stepPx <= 0.5) return;
  final paint = ui.Paint()
    ..color = _fadeColor(color, vis)
    ..strokeWidth = 1.0;
  final left = startX ?? pageRect.left;
  final right = pageRect.right;
  final first = math.max(0, ((visible.top - startY) / stepPx).floor());
  final last = ((math.min(visible.bottom, endY) - startY) / stepPx).ceil();
  for (var i = first; i <= last; i++) {
    final y = startY + i * stepPx;
    if (y > endY || y < pageRect.top) continue;
    canvas.drawLine(ui.Offset(left, y), ui.Offset(right, y), paint);
  }
}

void _drawGridRules(
  ui.Canvas canvas,
  ui.Rect pageRect,
  ui.Rect visible, {
  required double stepPx,
  required ui.Color color,
}) {
  final vis = _stepVisibility(stepPx);
  if (vis <= 0.01 || stepPx <= 0.5) return;
  final paint = ui.Paint()
    ..color = _fadeColor(color, vis)
    ..strokeWidth = 1.0;
  final firstCol = math.max(1, ((visible.left - pageRect.left) / stepPx).floor());
  final lastCol = ((visible.right - pageRect.left) / stepPx).ceil();
  for (var c = firstCol; c <= lastCol; c++) {
    final x = pageRect.left + c * stepPx;
    if (x >= pageRect.right) break;
    canvas.drawLine(ui.Offset(x, visible.top), ui.Offset(x, visible.bottom), paint);
  }
  final firstRow = math.max(1, ((visible.top - pageRect.top) / stepPx).floor());
  final lastRow = ((visible.bottom - pageRect.top) / stepPx).ceil();
  for (var r = firstRow; r <= lastRow; r++) {
    final y = pageRect.top + r * stepPx;
    if (y >= pageRect.bottom) break;
    canvas.drawLine(ui.Offset(visible.left, y), ui.Offset(visible.right, y), paint);
  }
}

void _drawDotGrid(
  ui.Canvas canvas,
  ui.Rect pageRect,
  ui.Rect visible, {
  required double stepPx,
  required double pxPerMm,
  double minDiameter = 1.2,
  required ui.Color color,
}) {
  final vis = _stepVisibility(stepPx);
  if (vis <= 0.01 || stepPx <= 0.5) return;
  final firstCol = math.max(1, ((visible.left - pageRect.left) / stepPx).floor());
  final lastCol = ((visible.right - pageRect.left) / stepPx).ceil();
  final firstRow = math.max(1, ((visible.top - pageRect.top) / stepPx).floor());
  final lastRow = ((visible.bottom - pageRect.top) / stepPx).ceil();
  final points = <ui.Offset>[];
  for (var r = firstRow; r <= lastRow; r++) {
    final y = pageRect.top + r * stepPx;
    if (y >= pageRect.bottom) break;
    for (var c = firstCol; c <= lastCol; c++) {
      final x = pageRect.left + c * stepPx;
      if (x >= pageRect.right) break;
      points.add(ui.Offset(x, y));
    }
  }
  if (points.isEmpty) return;
  canvas.drawPoints(ui.PointMode.points, points, _dotPaint(_fadeColor(color, vis), pxPerMm, minDiameter: minDiameter));
}

double paperDotDiameter(double pxPerMm, {double minDiameter = 1.2}) => (1.3 * pxPerMm).clamp(minDiameter, 3.6);

bool showFineDots(double alpha) => alpha > .02;

ui.Paint _dotPaint(ui.Color color, double pxPerMm, {double minDiameter = 1.2}) => ui.Paint()
  ..color = color
  ..strokeCap = ui.StrokeCap.round
  ..strokeWidth = paperDotDiameter(pxPerMm, minDiameter: minDiameter);

void paintInfinitePaper(
  ui.Canvas canvas,
  ui.Size viewport,
  core.PaperSpecOut spec,
  InfinitePatternFrame? patternFrame, {
  DotPeriod? period,
}) {
  final rect = Offset.zero & viewport;
  canvas.drawRect(rect, ui.Paint()..color = ui.Color(spec.paperColor));
  if (spec.pattern == core.PaperPattern.blank || patternFrame == null || rect.isEmpty) {
    return;
  }

  final coarse = patternFrame.coarseSpacingPx.toDouble();
  final fine = patternFrame.fineSpacingPx.toDouble();
  final fineAlpha = patternFrame.fineAlpha.toDouble().clamp(0.0, 1.0);
  final phaseX = patternFrame.phaseXPx.toDouble();
  final phaseY = patternFrame.phaseYPx.toDouble();
  if (coarse <= 1.0 || fine <= 0.5) return;

  final baseColor = paperRuleColor(spec, infinite: true);
  final effectiveKind = spec.pattern == core.PaperPattern.customPattern
      ? spec.basePattern
      : spec.pattern;

  switch (effectiveKind) {
    case core.PaperPattern.lined:
    case core.PaperPattern.cornell:
      _paintInfiniteHorizontal(canvas, viewport, coarse, fine, phaseY, fineAlpha, baseColor);
    case core.PaperPattern.music:
      _paintInfiniteMusic(canvas, viewport, coarse, phaseY, baseColor);
    case core.PaperPattern.dotted:
      _paintInfiniteDots(
        canvas,
        viewport,
        spec.pattern == core.PaperPattern.customPattern ? spec.spacingMm : 8.0,
        fine,
        phaseX,
        phaseY,
        fineAlpha,
        baseColor,
        period,
      );
    case core.PaperPattern.grid:
    case core.PaperPattern.customPattern:
    case core.PaperPattern.blank:
    case core.PaperPattern.customImage:
      _paintInfiniteHorizontal(canvas, viewport, coarse, fine, phaseY, fineAlpha, baseColor);
      _paintInfiniteVertical(canvas, viewport, coarse, fine, phaseX, fineAlpha, baseColor);
    default:
      return;
  }
}

void _paintInfiniteHorizontal(
  ui.Canvas canvas,
  ui.Size viewport,
  double coarse,
  double fine,
  double phaseY,
  double fineAlpha,
  ui.Color baseColor,
) {
  final coarsePaint = ui.Paint()
    ..color = baseColor
    ..strokeWidth = 1.0;
  final finePaint = fineAlpha > 0.02
      ? (ui.Paint()
          ..color = _fadeColor(baseColor, fineAlpha)
          ..strokeWidth = 1.0)
      : null;

  final startIdx = -(phaseY / fine).floor();
  for (var i = startIdx;; i++) {
    final y = phaseY + i * fine;
    if (y > viewport.height + 1.0) break;
    if (y < -1.0) continue;
    if (i % 4 == 0) {
      canvas.drawLine(ui.Offset(0, y), ui.Offset(viewport.width, y), coarsePaint);
    } else if (finePaint != null) {
      canvas.drawLine(ui.Offset(0, y), ui.Offset(viewport.width, y), finePaint);
    }
  }
}

void _paintInfiniteVertical(
  ui.Canvas canvas,
  ui.Size viewport,
  double coarse,
  double fine,
  double phaseX,
  double fineAlpha,
  ui.Color baseColor,
) {
  final coarsePaint = ui.Paint()
    ..color = baseColor
    ..strokeWidth = 1.0;
  final finePaint = fineAlpha > 0.02
      ? (ui.Paint()
          ..color = _fadeColor(baseColor, fineAlpha)
          ..strokeWidth = 1.0)
      : null;

  final startIdx = -(phaseX / fine).floor();
  for (var i = startIdx;; i++) {
    final x = phaseX + i * fine;
    if (x > viewport.width + 1.0) break;
    if (x < -1.0) continue;
    if (i % 4 == 0) {
      canvas.drawLine(ui.Offset(x, 0), ui.Offset(x, viewport.height), coarsePaint);
    } else if (finePaint != null) {
      canvas.drawLine(ui.Offset(x, 0), ui.Offset(x, viewport.height), finePaint);
    }
  }
}

class DotPeriod {
  DotPeriod(this.width, this.step, this.origin) {
    final end = origin + ((width + 4) / step).ceil() + 16;
    allColumns = Float64List(end - origin + 1);
    final coarse = <double>[], fine = <double>[];
    for (var i = origin; i <= end; i++) {
      allColumns[i - origin] = i * step;
      (i % 4 == 0 ? coarse : fine).add(i * step);
    }
    coarseColumns = Float64List.fromList(coarse);
    fineColumns = Float64List.fromList(fine);
  }

  final double width;
  final double step;
  final int origin;
  late final Float64List coarseColumns;
  late final Float64List fineColumns;
  late final Float64List allColumns;

  int get bytes => allColumns.lengthInBytes * 2;

  bool covers(double width, double step, int start) =>
      this.width == width && this.step == step && start >= origin && start <= origin + 15;
}

void _paintInfiniteDots(
  ui.Canvas canvas,
  ui.Size viewport,
  double spacingMm,
  double fine,
  double phaseX,
  double phaseY,
  double fineAlpha,
  ui.Color baseColor,
  DotPeriod? period,
) {
  final coarsePts = <ui.Offset>[];
  final finePts = <ui.Offset>[];
  final startX = -((phaseX + 2) / fine).floor();
  final startY = -((phaseY + 2) / fine).floor();

  List<double> shifted(Float64List columns) => [
    for (final dx in columns)
      if (dx >= startX * fine && phaseX + dx >= -2 && phaseX + dx <= viewport.width + 2) phaseX + dx,
  ];
  final repeat = period != null && period.covers(viewport.width, fine, startX);
  final coarse = repeat ? shifted(period.coarseColumns) : const <double>[];
  final other = repeat && showFineDots(fineAlpha) ? shifted(period.fineColumns) : const <double>[];
  final all = repeat && showFineDots(fineAlpha) ? shifted(period.allColumns) : const <double>[];
  for (var iy = startY;; iy++) {
    final y = phaseY + iy * fine;
    if (y > viewport.height + 2.0) break;
    if (y < -2.0) continue;
    final rowCoarse = iy % 4 == 0;
    if (repeat) {
      if (rowCoarse) {
        for (final x in coarse) {
          coarsePts.add(ui.Offset(x, y));
        }
      }
      for (final x in rowCoarse ? other : all) {
        finePts.add(ui.Offset(x, y));
      }
      continue;
    }
    for (var ix = startX;; ix++) {
      final x = phaseX + ix * fine;
      if (x > viewport.width + 2.0) break;
      if (x < -2.0) continue;
      if (rowCoarse && ix % 4 == 0) {
        coarsePts.add(ui.Offset(x, y));
      } else if (showFineDots(fineAlpha)) {
        finePts.add(ui.Offset(x, y));
      }
    }
  }

  final pxPerMm = fine / spacingMm;
  if (coarsePts.isNotEmpty) {
    canvas.drawPoints(ui.PointMode.points, coarsePts, _dotPaint(baseColor, pxPerMm * 4));
  }
  if (finePts.isNotEmpty) {
    canvas.drawPoints(ui.PointMode.points, finePts, _dotPaint(_fadeColor(baseColor, fineAlpha), pxPerMm));
  }
}

void _paintInfiniteMusic(
  ui.Canvas canvas,
  ui.Size viewport,
  double coarse,
  double phaseY,
  ui.Color baseColor,
) {
  final staffPaint = ui.Paint()
    ..color = baseColor
    ..strokeWidth = 1.0;
  final lineStep = coarse / 8.0;
  final startBand = -(phaseY / coarse).floor() - 1;
  for (var band = startBand;; band++) {
    final top = phaseY + band * coarse;
    if (top > viewport.height + coarse) break;
    if (top + 4 * lineStep < 0) continue;
    for (var l = 0; l < 5; l++) {
      final y = top + l * lineStep;
      if (y >= -1.0 && y <= viewport.height + 1.0) {
        canvas.drawLine(ui.Offset(0, y), ui.Offset(viewport.width, y), staffPaint);
      }
    }
  }
}

class PaperPreviewCard extends StatelessWidget {
  const PaperPreviewCard({
    super.key,
    required this.spec,
    this.pageWidthMm = 210.0,
    this.pageHeightMm = 297.0,
    this.backgroundImage,
    this.infinite = false,
  });

  final core.PaperSpecOut spec;
  final double pageWidthMm;
  final double pageHeightMm;
  final ui.Image? backgroundImage;
  final bool infinite;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _PaperPreviewPainter(
        spec: spec,
        pageWidthMm: pageWidthMm,
        pageHeightMm: pageHeightMm,
        backgroundImage: backgroundImage,
        infinite: infinite,
      ),
      child: const SizedBox.expand(),
    );
  }
}

class _PaperPreviewPainter extends CustomPainter {
  const _PaperPreviewPainter({
    required this.spec,
    required this.pageWidthMm,
    required this.pageHeightMm,
    required this.backgroundImage,
    required this.infinite,
  });

  final core.PaperSpecOut spec;
  final double pageWidthMm;
  final double pageHeightMm;
  final ui.Image? backgroundImage;
  final bool infinite;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (infinite) {
      final spacing = spec.pattern == core.PaperPattern.customPattern ? spec.spacingMm : 8.0;
      paintInfinitePaper(
        canvas,
        size,
        spec,
        InfinitePatternFrame(
          coarseSpacingPx: spacing * 4,
          fineSpacingPx: spacing,
          fineAlpha: 0.35,
          phaseXPx: 8,
          phaseYPx: 8,
        ),
      );
      return;
    }
    final scale = (pageWidthMm * (spec.pattern == core.PaperPattern.music ? 2.3 : 1.0) / size.width).clamp(1.0, 4.0);
    canvas.save();
    canvas.scale(1 / scale);
    paintPagePaper(
      canvas,
      Offset.zero & (size * scale),
      spec,
      pageWidthMm: pageWidthMm,
      pageHeightMm: pageHeightMm,
      backgroundImage: backgroundImage,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PaperPreviewPainter oldDelegate) =>
      oldDelegate.spec != spec ||
      oldDelegate.pageWidthMm != pageWidthMm ||
      oldDelegate.pageHeightMm != pageHeightMm ||
      oldDelegate.backgroundImage != backgroundImage ||
      oldDelegate.infinite != infinite;
}
