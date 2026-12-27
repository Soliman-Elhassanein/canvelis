import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../embeds/embed_bar.dart' show EmbedControls;
import '../src/rust/api.dart' show ZoomGaugeOut;
import '../theme/brand.dart';
import '../theme/zoom_label.dart';

enum GaugeAction { zoomIn, zoomOut, fitAll, viewBack, fitPage, fitWidth }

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
    required this.onToggleMinimap,
    required this.onAction,
    this.onZoomToLog10,
    this.labelsOnLeft = true,
    this.avoid,
  });

  final double height;
  final String readout;
  final ZoomGaugeOut gauge;
  final List<String> bookmarkNames;

  final int? pageCount;
  final int activePage;
  final bool canViewBack;
  final bool minimapOpen;
  final bool zoomLocked;
  final ValueChanged<int> onJumpBookmark;
  final ValueChanged<int> onPage;
  final VoidCallback onPageMarker;
  final VoidCallback onToggleMinimap;
  final ValueChanged<GaugeAction> onAction;
  final void Function(double log10, {required bool recordHistory})? onZoomToLog10;

  final bool labelsOnLeft;
  final EmbedControls? avoid;

  static const width = 48.0;
  static const _button = 48.0;
  static const _maxPageLabels = 12;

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

  static (double, double) range(ZoomGaugeOut g) {
    final lo = g.minLog10;
    final hi = g.maxLog10;
    if (lo != null && hi != null) return (lo, hi);
    final values = [g.currentLog10, ...g.bookmarkLog10];
    return (math.min(-1.0, values.reduce(math.min)), math.max(math.log(16) / math.ln10, values.reduce(math.max)) + 1);
  }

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
    final pages = pageCount;
    final zoomButtons = pages == null && height >= 7 * _button;
    final inset = zoomButtons ? _button + 12 : 0.0;
    final scaleHeight = math.max(60.0, height - 2 * _button - 2 * inset);
    return RepaintBoundary(
      child: SizedBox(
      key: const ValueKey('depth-gauge'),
      width: width,
      height: height,
      child: Stack(clipBehavior: Clip.none, children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(width / 2),
              border: Border.all(color: t.line),
              boxShadow: t.pillShadows,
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
            icon: Icon(minimapOpen ? Icons.map : Icons.map_outlined, color: t.ink, size: 20,
              semanticLabel: minimapOpen ? 'Hide minimap' : 'Show minimap'),
            onPressed: onToggleMinimap,
          ),
        ),
        Positioned(
          top: _button + inset,
          left: 0,
          right: 0,
          height: scaleHeight,
          child: pages == null ? _zoomScale(context, scaleHeight) : _pageScale(context, scaleHeight, pages),
        ),
        if (zoomButtons)
          for (final zoomIn in [true, false])
            Positioned(
              top: zoomIn ? _button : null,
              bottom: zoomIn ? null : _button,
              width: width,
              height: _button,
              child: Center(child: IconButton(
                tooltip: zoomIn ? 'Zoom in' : 'Zoom out',
                icon: Icon(zoomIn ? Icons.add : Icons.remove, size: 24, semanticLabel: zoomIn ? 'Zoom in' : 'Zoom out'),
                style: IconButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size.square(32),
                  fixedSize: const Size.square(32),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  visualDensity: VisualDensity.standard,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  backgroundColor: t.hover,
                  foregroundColor: t.actionFill,
                  disabledBackgroundColor: t.hover.withValues(alpha: .5),
                  disabledForegroundColor: t.grip,
                  hoverColor: t.selected,
                ),
                onPressed: zoomLocked ? null : () => onAction(zoomIn ? GaugeAction.zoomIn : GaugeAction.zoomOut),
              )),
            ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          child: PopupMenuButton<GaugeAction>(
            key: const ValueKey('gauge-menu'),
            tooltip: 'View',
            popUpAnimationStyle: AnimationStyle.noAnimation,
            icon: Icon(Icons.menu, color: t.ink, size: 20, semanticLabel: 'View'),
            onSelected: onAction,
            itemBuilder: (_) => [
              const PopupMenuItem(height: 32, value: GaugeAction.fitAll, child: Text('Fit everything')),
              PopupMenuItem(height: 32, value: GaugeAction.viewBack, enabled: canViewBack, child: const Text('Previous view')),
              if (pages != null) ...const [
                PopupMenuItem(height: 32, value: GaugeAction.fitPage, child: Text('Fit page')),
                PopupMenuItem(height: 32, value: GaugeAction.fitWidth, child: Text('Fit width')),
              ],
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
        child: _TickLabel(avoid: avoid, child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(color: t.surface, borderRadius: BorderRadius.circular(6)),
          child: DefaultTextStyle(style: TextStyle(fontSize: 11, color: t.graphite), child: child),
        )),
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
              color: outlined ? t.surface : t.actionFill,
              borderRadius: BorderRadius.circular(15),
              border: outlined ? Border.all(color: t.markerText, width: 2) : null,
              boxShadow: [BoxShadow(color: t.shadow.withValues(alpha: 0.2), blurRadius: 6, offset: const Offset(0, 2))],
            ),
            child: DefaultTextStyle(
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: outlined ? t.markerText : t.onAction),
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

class _TickLabel extends SingleChildRenderObjectWidget {
  const _TickLabel({required this.avoid, required super.child});

  final EmbedControls? avoid;

  @override
  _TickBox createRenderObject(BuildContext context) => _TickBox(avoid);

  @override
  void updateRenderObject(BuildContext context, _TickBox renderObject) {
    renderObject.avoid = avoid;
  }
}

class _TickBox extends RenderProxyBox {
  _TickBox(this._avoid);

  EmbedControls? _avoid;

  set avoid(EmbedControls? value) {
    if (value == _avoid) return;
    if (attached) _avoid?.removeListener(markNeedsPaint);
    _avoid = value;
    if (attached) _avoid?.addListener(markNeedsPaint);
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _avoid?.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _avoid?.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  bool paintsChild(RenderObject child) => !(_avoid?.overlaps(this) ?? false);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child != null && paintsChild(child!)) super.paint(context, offset);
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
  final ZoomGaugeOut gauge;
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

    final ticks = DepthGauge.displayTicks(lo, hi, maxTicks: maxTicks);
    final content = Stack(
      clipBehavior: Clip.none,
      children: [
        for (var i = 1; i < ticks.length; i++)
          for (var dy = 21.0; dy < y(ticks[i - 1]) - y(ticks[i]) - 10; dy += 21)
            Positioned(
              top: y(ticks[i]) + dy,
              left: (DepthGauge.width - 8) / 2,
              width: 8,
              height: 1,
              child: ColoredBox(color: t.line),
            ),
        for (final v in ticks) ...[
          Positioned(
            top: y(v) - 0.5,
            left: (DepthGauge.width - 12) / 2,
            width: 12,
            height: 1,
            child: ColoredBox(color: t.edge),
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
