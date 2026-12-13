import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../src/rust/api.dart' as core;
import '../theme/brand.dart';
import '../theme/zoom_label.dart';

/// Actions in the gauge's menu.
enum GaugeAction { zoomIn, zoomOut, home, fitAll, viewBack, fitPage, fitWidth, bookmarks }

/// A slim ruler on the canvas edge. On an Infinite canvas it shows how deep you are, with a flag for
/// each bookmark; on a Pages canvas it shows page numbers. The minimap opens from its top handle.
class DepthGauge extends StatelessWidget {
  const DepthGauge({
    super.key,
    required this.height,
    required this.readout,
    required this.gauge,
    required this.bookmarkNames,
    required this.pageCount,
    required this.activePage,
    required this.canViewBack,
    required this.minimapOpen,
    required this.zoomLocked,
    required this.onJumpBookmark,
    required this.onPage,
    required this.onPageMarker,
    required this.onAddBookmark,
    required this.onToggleMinimap,
    required this.onAction,
    this.labelsOnLeft = true,
  });

  final double height;
  final String readout;
  final core.ZoomGaugeOut gauge;
  final List<String> bookmarkNames;

  /// Pages on a Pages canvas; null on an Infinite canvas.
  final int? pageCount;
  final int activePage;
  final bool canViewBack;
  final bool minimapOpen;
  final bool zoomLocked;
  final ValueChanged<int> onJumpBookmark;
  final ValueChanged<int> onPage;
  final VoidCallback onPageMarker;
  final VoidCallback onAddBookmark;
  final VoidCallback onToggleMinimap;
  final ValueChanged<GaugeAction> onAction;

  /// Labels and the marker sit on the canvas side: left of a right-edge gauge, right of a left one.
  final bool labelsOnLeft;

  static const width = 48.0;
  static const _button = 48.0;
  static const _maxPageLabels = 12;

  /// The pages whose numbers show: all up to 12, else 12 evenly spaced that include [active].
  static List<int> visiblePages(int count, int active) {
    if (count <= _maxPageLabels) return [for (var i = 0; i < count; i++) i];
    final picks = <int>{for (var k = 0; k < _maxPageLabels - 1; k++) (k * (count - 1) / (_maxPageLabels - 2)).round()};
    picks.add(active);
    final sorted = picks.toList()..sort();
    while (sorted.length > _maxPageLabels) {
      final drop = sorted.where((p) => p != active && p != 0 && p != count - 1).reduce(
        (a, b) => (a - active).abs() < (b - active).abs() ? a : b);
      sorted.remove(drop);
    }
    return sorted;
  }

  /// The log10 range the scale spans. With Infinite zoom off it's the canvas's real limits;
  /// with it on, it grows to cover the current depth and every bookmark, plus one decade.
  static (double, double) range(core.ZoomGaugeOut g) {
    final lo = g.minLog10;
    final hi = g.maxLog10;
    if (lo != null && hi != null) return (lo, hi);
    final values = [g.currentLog10, ...g.bookmarkLog10];
    return (math.min(-1.0, values.reduce(math.min)), math.max(math.log(16) / math.ln10, values.reduce(math.max)) + 1);
  }

  /// Labeled ticks inside [range]: 1×, 16×, 1/10× and powers of ten, thinned to at most 7.
  static List<double> ticks(double lo, double hi) {
    final candidates = <double>{-1, 0, math.log(16) / math.ln10};
    for (final n in [3, 6, 9, 12, 18, 24, 36, 50, 75, 100, 150, 200, 300, 500, 1000]) {
      candidates.add(n.toDouble());
    }
    final inside = candidates.where((v) => v >= lo - 1e-9 && v <= hi + 1e-9).toList()..sort();
    if (inside.length <= 7) return inside;
    final step = (inside.length - 1) / 6;
    return {for (var k = 0; k <= 6; k++) inside[(k * step).round()]}.toList()..sort();
  }

  static String tickLabel(double log10) {
    const sup = ['⁰', '¹', '²', '³', '⁴', '⁵', '⁶', '⁷', '⁸', '⁹'];
    if (log10 < 3) {
      final m = math.pow(10, log10.abs()).round();
      return log10 < 0 ? '1/$m×' : '$m×';
    }
    final exp = log10.round().toString().split('').map((d) => sup[int.parse(d)]).join();
    return '1×10$exp';
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final scaleHeight = math.max(60.0, height - 3 * _button);
    final pages = pageCount;
    return RepaintBoundary(
      child: SizedBox(
      key: const ValueKey('depth-gauge'),
      width: width,
      height: height,
      child: Stack(clipBehavior: Clip.none, children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.surface.withValues(alpha: 0.95),
              borderRadius: BorderRadius.circular(width / 2),
              border: Border.all(color: t.line),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 12, offset: const Offset(0, 3))],
            ),
          ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: IconButton(
            key: const ValueKey('gauge-minimap-handle'),
            tooltip: minimapOpen ? 'Hide minimap' : 'Show minimap',
            style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(_button, _button)),
            icon: Icon(minimapOpen ? Icons.map : Icons.map_outlined, color: t.ink, size: 20,
              semanticLabel: minimapOpen ? 'Hide minimap' : 'Show minimap'),
            onPressed: onToggleMinimap,
          ),
        ),
        Positioned(
          top: _button,
          left: 0,
          right: 0,
          height: scaleHeight,
          child: pages == null ? _zoomScale(context, scaleHeight) : _pageScale(context, scaleHeight, pages),
        ),
        Positioned(
          bottom: _button,
          left: 0,
          right: 0,
          child: IconButton(
            key: const ValueKey('gauge-add-flag'),
            tooltip: 'Add bookmark',
            style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(_button, _button)),
            icon: Icon(Icons.bookmark_add_outlined, color: t.ink, size: 20, semanticLabel: 'Add bookmark'),
            onPressed: onAddBookmark,
          ),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          child: PopupMenuButton<GaugeAction>(
            key: const ValueKey('gauge-menu'),
            tooltip: 'View',
            popUpAnimationStyle: AnimationStyle.noAnimation,
            style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(_button, _button)),
            icon: Icon(Icons.more_horiz, color: t.ink, size: 20, semanticLabel: 'View'),
            onSelected: onAction,
            itemBuilder: (_) => [
              PopupMenuItem(value: GaugeAction.zoomIn, height: 48, enabled: !zoomLocked, child: const Text('Zoom in')),
              PopupMenuItem(value: GaugeAction.zoomOut, height: 48, enabled: !zoomLocked, child: const Text('Zoom out')),
              const PopupMenuDivider(),
              const PopupMenuItem(value: GaugeAction.home, height: 48, child: Text('Home')),
              const PopupMenuItem(value: GaugeAction.fitAll, height: 48, child: Text('Fit everything')),
              PopupMenuItem(value: GaugeAction.viewBack, height: 48, enabled: canViewBack, child: const Text('Previous view')),
              if (pages != null) ...const [
                PopupMenuItem(value: GaugeAction.fitPage, height: 48, child: Text('Fit page')),
                PopupMenuItem(value: GaugeAction.fitWidth, height: 48, child: Text('Fit width')),
              ],
              const PopupMenuItem(value: GaugeAction.bookmarks, height: 48, child: Text('Bookmarks…')),
            ],
          ),
        ),
      ]),
    ),
    );
  }

  Widget _label(BuildContext context, double y, Widget child) {
    final t = BrandTokens.of(context);
    return Positioned(
      top: y - 11,
      height: 22,
      left: labelsOnLeft ? null : width + 6,
      right: labelsOnLeft ? width + 6 : null,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(color: t.surface.withValues(alpha: 0.85), borderRadius: BorderRadius.circular(6)),
          child: DefaultTextStyle(style: TextStyle(fontSize: 11, color: t.graphite), child: child),
        ),
      ),
    );
  }

  Widget _marker(BuildContext context, double y, Widget child, {Key? key, VoidCallback? onTap, String? semanticLabel}) {
    final t = BrandTokens.of(context);
    return Positioned(
      top: y - 24,
      height: 48,
      left: labelsOnLeft ? null : 2,
      right: labelsOnLeft ? 2 : null,
      child: Semantics(
        container: true,
        button: onTap != null,
        label: semanticLabel,
        excludeSemantics: semanticLabel != null,
        child: GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minWidth: 48),
            margin: const EdgeInsets.symmetric(vertical: 9),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: t.penTip,
              borderRadius: BorderRadius.circular(15),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.2), blurRadius: 6, offset: const Offset(0, 2))],
            ),
            child: DefaultTextStyle(
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: t.onPenTip),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  Widget _zoomScale(BuildContext context, double h) {
    final t = BrandTokens.of(context);
    final (lo, hi) = range(gauge);
    double y(double v) => (hi - v.clamp(lo, hi)) / (hi - lo) * h;
    return Stack(clipBehavior: Clip.none, children: [
      for (final v in ticks(lo, hi)) ...[
        Positioned(
          top: y(v) - 0.5,
          right: 12,
          width: 12,
          height: 1,
          child: ColoredBox(color: t.graphite.withValues(alpha: 0.6)),
        ),
        _label(context, y(v), ZoomLabel(tickLabel(v))),
      ],
      for (var i = 0; i < gauge.bookmarkLog10.length; i++)
        Positioned(
          top: y(gauge.bookmarkLog10[i]) - 12,
          left: 0,
          width: 30,
          height: 24,
          child: Tooltip(
            message: i < bookmarkNames.length ? bookmarkNames[i] : 'Bookmark',
            child: Semantics(
              container: true,
              button: true,
              label: 'Jump to bookmark ${i < bookmarkNames.length ? bookmarkNames[i] : i + 1}',
              excludeSemantics: true,
              child: GestureDetector(
                key: ValueKey('gauge-flag-$i'),
                behavior: HitTestBehavior.opaque,
                onTap: () => onJumpBookmark(i),
                child: CustomPaint(painter: _FlagPainter(t.ink)),
              ),
            ),
          ),
        ),
      _marker(context, y(gauge.currentLog10), ZoomLabel(readout),
        semanticLabel: 'Zoom $readout'),
    ]);
  }

  Widget _pageScale(BuildContext context, double h, int count) {
    final t = BrandTokens.of(context);
    double y(int page) => (page + 0.5) / count * h;
    int pageAt(double dy) => (dy / h * count).floor().clamp(0, count - 1);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onVerticalDragUpdate: (d) {
        final page = pageAt(d.localPosition.dy);
        if (page != activePage) onPage(page);
      },
      child: Stack(clipBehavior: Clip.none, children: [
        for (final page in visiblePages(count, activePage))
          if (page != activePage)
            Positioned(
              top: y(page) - 12,
              left: 0,
              right: 0,
              height: 24,
              child: Semantics(
                container: true,
                button: true,
                label: 'Go to page ${page + 1}',
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onPage(page),
                  child: Center(
                    child: Text('${page + 1}', style: TextStyle(fontSize: 11, color: t.graphite,
                      fontFeatures: const [FontFeature.tabularFigures()])),
                  ),
                ),
              ),
            ),
        _marker(
          context,
          y(activePage),
          Text('${activePage + 1} / $count', style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
          key: const ValueKey('page-indicator-pill'),
          onTap: onPageMarker,
          semanticLabel: 'Page ${activePage + 1} of $count, open pages',
        ),
      ]),
    );
  }
}

class _FlagPainter extends CustomPainter {
  const _FlagPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height / 2;
    canvas.drawPath(
      Path()
        ..moveTo(8, cy - 6)
        ..lineTo(20, cy)
        ..lineTo(8, cy + 6)
        ..close(),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_FlagPainter old) => old.color != color;
}
