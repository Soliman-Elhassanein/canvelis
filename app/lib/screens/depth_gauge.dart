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
    this.onZoomToLog10,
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
  final void Function(double log10, {required bool recordHistory})? onZoomToLog10;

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

  /// Labeled ticks evenly distributed inside `[lo, hi]`, up to [maxTicks] (clamped to 2..7).
  static List<double> displayTicks(double lo, double hi, {int maxTicks = 7}) {
    final limit = maxTicks.clamp(2, 7);
    final base = ticks(lo, hi, maxTicks: limit);
    if (!lo.isFinite || !hi.isFinite || hi <= lo + 1e-9 || lo < -2.5 || hi > 3.0) {
      return base;
    }
    final span = hi - lo;
    final hasLo = (base.first - lo).abs() <= 1e-4;
    final hasHi = (base.last - hi).abs() <= 1e-4;
    if (hasLo && hasHi && base.length <= limit) return base;
    final keep = base
        .where((v) => (v - lo).abs() > span * 0.14 && (hi - v).abs() > span * 0.14)
        .toList();
    final interiorLimit = math.max(0, limit - 2);
    if (keep.length > interiorLimit) {
      if (interiorLimit == 0) return [lo, hi];
      final step = keep.length / interiorLimit;
      final sampled = <double>[
        for (var k = 0; k < interiorLimit; k++) keep[((k + 0.5) * step).floor()],
      ];
      return [lo, ...sampled, hi];
    }
    return [lo, ...keep, hi];
  }

  /// Labeled ticks evenly distributed inside `[lo, hi]`, up to [maxTicks] (clamped to 2..7).
  static List<double> ticks(double lo, double hi, {int maxTicks = 7}) {
    final limit = maxTicks.clamp(2, 7);
    if (!lo.isFinite || !hi.isFinite) return const [0.0];
    if (hi <= lo + 1e-9) return [lo];
    final span = hi - lo;
    if (lo >= -2.5 && hi <= 3.0 && span <= 3.6) {
      final landmarks = [-2.0, -1.0, 0.0, math.log(16) / math.ln10, 2.0, 3.0]
          .where((v) => v >= lo - 1e-9 && v <= hi + 1e-9)
          .toList();
      if (landmarks.length >= 2) {
        if (landmarks.length <= limit) return landmarks;
        final step = (landmarks.length - 1) / (limit - 1);
        return {for (var k = 0; k < limit; k++) landmarks[(k * step).round()]}.toList()..sort();
      }
    }
    final minStep = (lo < -3.0 || hi > 3.0) ? 1.0 : 0.1;
    final startExp = (math.log(math.max(minStep, span / (limit * 2))) / math.ln10).floor();
    for (var exp = startExp; exp <= startExp + 12; exp++) {
      final scale = math.pow(10.0, exp).toDouble();
      for (final mult in [1.0, 2.0, 5.0]) {
        final step = mult * scale;
        if (step < minStep - 1e-12) continue;
        final first = (lo / step - 1e-9).ceil();
        final last = (hi / step + 1e-9).floor();
        final count = last - first + 1;
        if (count >= 2 && count <= limit) {
          return [
            for (var k = first; k <= last; k++)
              k == 0
                  ? 0.0
                  : step < 1.0
                      ? (k * step * 1000).roundToDouble() / 1000
                      : (k * step).roundToDouble(),
          ];
        }
      }
    }
    return [lo, hi];
  }

  static String tickLabel(double log10) {
    const sup = ['⁰', '¹', '²', '³', '⁴', '⁵', '⁶', '⁷', '⁸', '⁹'];
    if (!log10.isFinite) return '1×';
    if (log10.abs() < 3 - 1e-9) {
      final mag = math.pow(10, log10.abs()).toDouble();
      final tenths = (mag * 10).round();
      if (tenths == 10) return '1×';
      final whole = tenths ~/ 10;
      final frac = tenths % 10;
      final num = frac == 0 ? '$whole' : '$whole.$frac';
      return log10 < 0 ? '1/$num×' : '$num×';
    }
    final exp = log10.round();
    final sign = exp < 0 ? '⁻' : '';
    final digits = exp.abs().toString().split('').map((d) => sup[int.parse(d)]).join();
    return '1×10$sign$digits';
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

  Widget _marker(
    BuildContext context,
    double y,
    Widget child, {
    Key? key,
    VoidCallback? onTap,
    bool outlined = false,
    String? semanticLabel,
  }) {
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
              color: outlined ? t.surface : t.penTip,
              borderRadius: BorderRadius.circular(15),
              border: outlined ? Border.all(color: t.penTip, width: 2) : null,
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.2), blurRadius: 6, offset: const Offset(0, 2))],
            ),
            child: DefaultTextStyle(
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: outlined ? t.penTip : t.onPenTip),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  Widget _zoomScale(BuildContext context, double h) => _ZoomScaleTrack(
    height: h,
    gauge: gauge,
    readout: readout,
    bookmarkNames: bookmarkNames,
    zoomLocked: zoomLocked,
    labelsOnLeft: labelsOnLeft,
    onJumpBookmark: onJumpBookmark,
    onZoomToLog10: onZoomToLog10,
    buildLabel: (y, child) => _label(context, y, child),
    buildMarker: (y, child, {required bool outlined, required String semanticLabel}) => _marker(
      context,
      y,
      child,
      key: const ValueKey('zoom-indicator-pill'),
      outlined: outlined,
      semanticLabel: semanticLabel,
    ),
  );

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

class _ZoomScaleTrack extends StatefulWidget {
  const _ZoomScaleTrack({
    required this.height,
    required this.gauge,
    required this.readout,
    required this.bookmarkNames,
    required this.zoomLocked,
    required this.labelsOnLeft,
    required this.onJumpBookmark,
    required this.onZoomToLog10,
    required this.buildLabel,
    required this.buildMarker,
  });

  final double height;
  final core.ZoomGaugeOut gauge;
  final String readout;
  final List<String> bookmarkNames;
  final bool zoomLocked;
  final bool labelsOnLeft;
  final ValueChanged<int> onJumpBookmark;
  final void Function(double log10, {required bool recordHistory})? onZoomToLog10;
  final Widget Function(double y, Widget child) buildLabel;
  final Widget Function(double y, Widget child, {required bool outlined, required String semanticLabel}) buildMarker;

  @override
  State<_ZoomScaleTrack> createState() => _ZoomScaleTrackState();
}

class _ZoomScaleTrackState extends State<_ZoomScaleTrack> {
  bool _recordedDragHistory = false;

  void _zoomAt(double dy, {required bool isTap}) {
    final cb = widget.onZoomToLog10;
    if (cb == null || widget.zoomLocked || widget.height <= 1e-6) return;
    final (lo, hi) = DepthGauge.range(widget.gauge);
    final span = hi - lo;
    if (span <= 1e-9 || !lo.isFinite || !hi.isFinite) return;
    final frac = (dy / widget.height).clamp(0.0, 1.0);
    final target = (hi - frac * span).clamp(lo, hi);
    final recordHistory = isTap || !_recordedDragHistory;
    if (!isTap && (target - widget.gauge.currentLog10).abs() > 1e-6) {
      _recordedDragHistory = true;
    }
    cb(target, recordHistory: recordHistory);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final h = widget.height;
    final (lo, hi) = DepthGauge.range(widget.gauge);
    final span = hi - lo;
    double y(double v) => span <= 1e-9 ? h / 2 : (hi - v.clamp(lo, hi)) / span * h;
    final maxTicks = math.max(2, math.min(7, (h / 28).floor()));
    final canScrub = !widget.zoomLocked && widget.onZoomToLog10 != null && span > 1e-9;

    final above = widget.gauge.currentLog10 > hi + 1e-4;
    final below = widget.gauge.currentLog10 < lo - 1e-4;
    final markerPrefix = above ? '▲ ' : below ? '▼ ' : '';
    final markerSemantic = above
        ? 'Zoom ${widget.readout}, above gauge range'
        : below
            ? 'Zoom ${widget.readout}, below gauge range'
            : 'Zoom ${widget.readout}';

    final content = Stack(
      clipBehavior: Clip.none,
      children: [
        for (final v in DepthGauge.displayTicks(lo, hi, maxTicks: maxTicks)) ...[
          Positioned(
            top: y(v) - 0.5,
            right: 12,
            width: 12,
            height: 1,
            child: ColoredBox(color: t.graphite.withValues(alpha: 0.6)),
          ),
          widget.buildLabel(y(v), ZoomLabel(DepthGauge.tickLabel(v))),
        ],
        for (var i = 0; i < widget.gauge.bookmarkLog10.length; i++)
          Positioned(
            top: y(widget.gauge.bookmarkLog10[i]) - 12,
            left: 0,
            width: 30,
            height: 24,
            child: Tooltip(
              message: i < widget.bookmarkNames.length ? widget.bookmarkNames[i] : 'Bookmark',
              child: Semantics(
                container: true,
                button: true,
                label: 'Jump to bookmark ${i < widget.bookmarkNames.length ? widget.bookmarkNames[i] : i + 1}',
                excludeSemantics: true,
                child: GestureDetector(
                  key: ValueKey('gauge-flag-$i'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onJumpBookmark(i),
                  child: CustomPaint(painter: _FlagPainter(t.ink)),
                ),
              ),
            ),
          ),
        widget.buildMarker(
          y(widget.gauge.currentLog10),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (markerPrefix.isNotEmpty) Text(markerPrefix),
              ZoomLabel(widget.readout),
            ],
          ),
          outlined: above || below,
          semanticLabel: markerSemantic,
        ),
      ],
    );

    if (!canScrub) return content;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpDown,
      child: GestureDetector(
        key: const ValueKey('zoom-gauge-track'),
        behavior: HitTestBehavior.opaque,
        onTapUp: (d) => _zoomAt(d.localPosition.dy, isTap: true),
        onVerticalDragStart: (d) {
          _recordedDragHistory = false;
          _zoomAt(d.localPosition.dy, isTap: false);
        },
        onVerticalDragUpdate: (d) => _zoomAt(d.localPosition.dy, isTap: false),
        onVerticalDragEnd: (_) => _recordedDragHistory = false,
        onVerticalDragCancel: () => _recordedDragHistory = false,
        child: content,
      ),
    );
  }
}
