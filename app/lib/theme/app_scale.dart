import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../settings.dart';

/// Minimum logical short-side extent preserved when scaling up chrome on narrow viewports.
const double minScaledLogicalShortSide = 300.0;

/// Returns the effective UI scale factor for a window of [width] by [height].
///
/// Scales at or below `1.0` are always respected; upward scaling is capped so
/// the scaled logical short side never shrinks below [minScaledLogicalShortSide].
double effectiveUiScale(double requested, double width, double height) {
  final normalized = normalizeUiScale(requested);
  if (!width.isFinite || !height.isFinite || width <= 0 || height <= 0) {
    return normalized;
  }
  final shortSide = math.min(width, height);
  final maxForViewport =
      math.max(1.0, shortSide / minScaledLogicalShortSide).clamp(1.0, maxUiScale);
  return normalized.clamp(minUiScale, maxForViewport).toDouble();
}

/// Exposes the active [scale], [requestedScale], and [maxScale] for this viewport.
class AppScale extends InheritedWidget {
  const AppScale({
    super.key,
    required this.scale,
    required this.requestedScale,
    this.maxScale = maxUiScale,
    required super.child,
  });

  final double scale;
  final double requestedScale;
  final double maxScale;

  static AppScale? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScale>();

  static double of(BuildContext context) => maybeOf(context)?.scale ?? defaultUiScale;

  /// Returns the highest UI scale factor the current viewport permits without overflow.
  static double maxFor(BuildContext context) {
    final inherited = maybeOf(context);
    if (inherited != null) return inherited.maxScale;
    final size = MediaQuery.maybeSizeOf(context);
    if (size == null) return maxUiScale;
    return effectiveUiScale(maxUiScale, size.width, size.height);
  }

  @override
  bool updateShouldNotify(AppScale oldWidget) =>
      scale != oldWidget.scale ||
      requestedScale != oldWidget.requestedScale ||
      maxScale != oldWidget.maxScale;
}

/// Scales [child] around the top-left origin so all app chrome shrinks or grows cleanly.
///
/// Places `OverflowBox` outside `Transform.scale` so pointer hit-testing works across
/// the entire window bounds even when scaling below `1.0` expands logical dimensions.
class AppScaleWrapper extends StatelessWidget {
  const AppScaleWrapper({
    super.key,
    required this.scale,
    required this.child,
  });

  final double scale;
  final Widget child;

  static List<ui.DisplayFeature> _scaleDisplayFeatures(
    List<ui.DisplayFeature> features,
    double scale,
  ) =>
      [
        for (final feature in features)
          ui.DisplayFeature(
            bounds: Rect.fromLTRB(
              feature.bounds.left / scale,
              feature.bounds.top / scale,
              feature.bounds.right / scale,
              feature.bounds.bottom / scale,
            ),
            type: feature.type,
            state: feature.state,
          ),
      ];

  @override
  Widget build(BuildContext context) {
    final normalized = normalizeUiScale(scale);
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedWidth ||
            !constraints.hasBoundedHeight ||
            constraints.maxWidth <= 0 ||
            constraints.maxHeight <= 0) {
          return AppScale(scale: defaultUiScale, requestedScale: normalized, child: child);
        }

        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        final maxScale = effectiveUiScale(maxUiScale, width, height);
        final effective = effectiveUiScale(normalized, width, height);
        if ((effective - defaultUiScale).abs() < 1e-4) {
          return AppScale(
            scale: defaultUiScale,
            requestedScale: normalized,
            maxScale: maxScale,
            child: child,
          );
        }

        final scaledWidth = width / effective;
        final scaledHeight = height / effective;
        final mq = MediaQuery.maybeOf(context);
        final scaledMq = mq == null
            ? MediaQueryData(size: Size(scaledWidth, scaledHeight))
            : mq.copyWith(
                size: Size(scaledWidth, scaledHeight),
                devicePixelRatio: mq.devicePixelRatio * effective,
                padding: mq.padding / effective,
                viewPadding: mq.viewPadding / effective,
                viewInsets: mq.viewInsets / effective,
                systemGestureInsets: mq.systemGestureInsets / effective,
                displayFeatures: _scaleDisplayFeatures(mq.displayFeatures, effective),
              );

        return SizedBox(
          width: width,
          height: height,
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: scaledWidth,
            maxWidth: scaledWidth,
            minHeight: scaledHeight,
            maxHeight: scaledHeight,
            child: Transform.scale(
              scale: effective,
              alignment: Alignment.topLeft,
              child: MediaQuery(
                data: scaledMq,
                child: AppScale(
                  scale: effective,
                  requestedScale: normalized,
                  maxScale: maxScale,
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
