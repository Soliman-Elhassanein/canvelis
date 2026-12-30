import 'package:flutter/material.dart';

import '../performance.dart';
import '../theme/brand.dart';

class InkOverlay extends StatelessWidget {
  const InkOverlay({super.key, required this.display, required this.metrics});

  final ValueNotifier<InkSummary?> display;
  final Set<PerformanceMetric> metrics;

  @override
  Widget build(BuildContext context) {
    if (metrics.isEmpty) return const SizedBox.shrink();
    final tokens = BrandTokens.of(context);
    return IgnorePointer(child: SafeArea(child: Align(
      alignment: Alignment.topRight,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 64, 12, 12),
        child: RepaintBoundary(child: DecoratedBox(
          decoration: BoxDecoration(
            color: tokens.surface.withValues(alpha: .94),
            border: Border.all(color: tokens.line),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: ValueListenableBuilder(
              valueListenable: display,
              builder: (context, report, _) {
                String ms(double? n) => n == null ? '—' : reading(n, ' ms');
                return Text([
                  if (metrics.contains(PerformanceMetric.fps)) 'Ink FPS  ${report?.fps?.round() ?? "—"}',
                  if (metrics.contains(PerformanceMetric.latency)) 'App to raster  ${ms(report?.median)}',
                  if (metrics.contains(PerformanceMetric.rendering)) ...[
                    'Draw  ${ms(report?.draw)}',
                    'Raster  ${ms(report?.raster)}',
                  ],
                  if (metrics.contains(PerformanceMetric.dropped)) 'Est. missed ink slots  ${report?.dropped ?? "—"}',
                ].join('\n'), style: TextStyle(color: tokens.ink, fontSize: 12, fontFeatures: const [FontFeature.tabularFigures()]));
              },
            ),
          ),
        )),
      ),
    )));
  }
}
