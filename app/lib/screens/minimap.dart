import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas.dart' show highlighterInk;
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' as core;
import 'paper_painter.dart' show isDarkPaper, pageEdgeColor;
import '../theme/brand.dart';

/// Bottom-right colored minimap card with tap/slide navigation, brief grow+bounce animation,
/// Return chip, and centered Canvas map overlay.
class CanvasMinimapOverlay extends StatefulWidget {
  const CanvasMinimapOverlay({
    super.key,
    required this.viewportWidth,
    required this.viewportHeight,
    required this.rightInset,
    required this.bottomInset,
    required this.snapshot,
    required this.infinitePaperColor,
    this.highlighterOverlap = HighlighterOverlap.blend,
    required this.expanded,
    required this.onBeginNavigation,
    required this.onJumpNormalized,
    required this.onEndNavigation,
    required this.onExpand,
    required this.onCollapse,
    required this.onViewBack,
    required this.onFitAll,
    required this.onHome,
    required this.onJumpBookmark,
  });

  static const Size desktopCardSize = Size(168, 120);
  static const Size phoneCardSize = Size(140, 100);
  static const double _semiHeaderHeight = 56;

  static Size compactSizeForWidth(double viewportWidth) =>
      viewportWidth < 600 ? phoneCardSize : desktopCardSize;

  static Size semiFullscreenSize(double viewportWidth, double viewportHeight) {
    final narrow = viewportWidth < 600;
    final w = (viewportWidth * (narrow ? 0.90 : 0.78)).clamp(280.0, 900.0);
    final h = (viewportHeight * (narrow ? 0.62 : 0.72)).clamp(240.0, 620.0);
    return Size(w, h);
  }

  static double aspectForViewport(
    double viewportWidth,
    double viewportHeight, {
    required bool expanded,
  }) {
    if (!expanded) {
      final compact = compactSizeForWidth(viewportWidth);
      return compact.width / compact.height;
    }
    final panel = semiFullscreenSize(viewportWidth, viewportHeight);
    return panel.width / math.max(120.0, panel.height - _semiHeaderHeight);
  }

  final double viewportWidth;
  final double viewportHeight;
  final double rightInset;
  final double bottomInset;
  final core.MinimapSnapshot snapshot;
  final int? infinitePaperColor;
  final HighlighterOverlap highlighterOverlap;
  final bool expanded;
  final VoidCallback onBeginNavigation;
  final void Function(double nx, double ny) onJumpNormalized;
  final VoidCallback onEndNavigation;
  final VoidCallback onExpand;
  final VoidCallback onCollapse;
  final VoidCallback onViewBack;
  final VoidCallback onFitAll;
  final VoidCallback onHome;
  final void Function(int bookmarkIndex) onJumpBookmark;

  @override
  State<CanvasMinimapOverlay> createState() => _CanvasMinimapOverlayState();
}

class _CanvasMinimapOverlayState extends State<CanvasMinimapOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _bounce;
  late final Animation<double> _scale;
  Timer? _settleTimer;
  int? _activePointer;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _bounce = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 180),
    );
    _scale = Tween<double>(begin: 1.0, end: 1.12).animate(
      CurvedAnimation(
        parent: _bounce,
        curve: Curves.easeOutBack,
        reverseCurve: Curves.easeOutCubic,
      ),
    );
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    _bounce.dispose();
    super.dispose();
  }

  void _startBounce() {
    _settleTimer?.cancel();
    if (MediaQuery.disableAnimationsOf(context)) {
      _bounce.value = 0;
      return;
    }
    unawaited(_bounce.forward());
  }

  void _scheduleBounceReverse() {
    _settleTimer?.cancel();
    if (MediaQuery.disableAnimationsOf(context)) {
      _bounce.value = 0;
      return;
    }
    _settleTimer = Timer(const Duration(milliseconds: 240), () {
      if (mounted && !_dragging) {
        unawaited(_bounce.reverse());
      }
    });
  }

  void _handlePointerDown(PointerDownEvent event, Size size, {required bool animateBounce}) {
    if (_activePointer != null) return;
    _activePointer = event.pointer;
    _dragging = true;
    if (animateBounce) _startBounce();
    widget.onBeginNavigation();
    _jumpAt(event.localPosition, size);
  }

  void _handlePointerMove(PointerMoveEvent event, Size size) {
    if (event.pointer != _activePointer) return;
    _jumpAt(event.localPosition, size);
  }

  void _handlePointerDone(PointerEvent event, {required bool animateBounce}) {
    if (event.pointer != _activePointer) return;
    _activePointer = null;
    _dragging = false;
    widget.onEndNavigation();
    if (animateBounce) _scheduleBounceReverse();
  }

  void _jumpAt(Offset local, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final nx = (local.dx / size.width).clamp(0.0, 1.0);
    final ny = (local.dy / size.height).clamp(0.0, 1.0);
    widget.onJumpNormalized(nx, ny);
  }

  Widget _buildMapSurface({
    required Key key,
    required Size size,
    required bool drawPins,
    required bool animateBounce,
  }) =>
      Listener(
        key: key,
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) => _handlePointerDown(e, size, animateBounce: animateBounce),
        onPointerMove: (e) => _handlePointerMove(e, size),
        onPointerUp: (e) => _handlePointerDone(e, animateBounce: animateBounce),
        onPointerCancel: (e) => _handlePointerDone(e, animateBounce: animateBounce),
        child: CustomPaint(
          painter: _MinimapPainter(
            tokens: BrandTokens.of(context),
            snapshot: widget.snapshot,
            infinitePaperColor: widget.infinitePaperColor,
            highlighterOverlap: widget.highlighterOverlap,
            drawPins: drawPins,
            compact: animateBounce,
            viewportAspect: widget.viewportWidth / math.max(1.0, widget.viewportHeight),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (widget.expanded) {
      return _buildSemiFullscreen(context);
    }
    final cardSize = CanvasMinimapOverlay.compactSizeForWidth(widget.viewportWidth);
    final cornerRight = widget.rightInset + 6;
    final cornerBottom = widget.bottomInset + 6;

    return Positioned(
      right: cornerRight,
      bottom: cornerBottom,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (widget.snapshot.canViewBack) ...[
            Tooltip(
              message: 'Return to previous view',
              child: Semantics(
                button: true,
                label: 'Return to previous view',
                excludeSemantics: true,
                child: Material(
                  key: const ValueKey('minimap-return-chip'),
                  color: BrandTokens.of(context).surface,
                  elevation: 2,
                  shape: StadiumBorder(
                    side: BorderSide(color: BrandTokens.of(context).line),
                  ),
                  child: InkWell(
                    customBorder: const StadiumBorder(),
                    onTap: widget.onViewBack,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.u_turn_left, size: 18, color: BrandTokens.of(context).ink),
                            SizedBox(width: 6),
                            Text(
                              'Return',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: BrandTokens.of(context).ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          ScaleTransition(
            key: const ValueKey('minimap-bounce-scale'),
            scale: _scale,
            alignment: Alignment.bottomRight,
            child: Semantics(
              container: true,
              label: 'Canvas minimap, tap to jump or slide to pan',
              child: Container(
                key: const ValueKey('minimap-card'),
                width: cardSize.width,
                height: cardSize.height,
                decoration: BoxDecoration(
                  color: BrandTokens.of(context).surface.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: BrandTokens.of(context).line, width: 1.0),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.12),
                      blurRadius: 10,
                      offset: Offset(0, 3),
                    ),
                  ],
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: _buildMapSurface(
                        key: const ValueKey('minimap-surface'),
                        size: cardSize,
                        drawPins: true,
                        animateBounce: true,
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      child: IconButton(
                        key: const ValueKey('minimap-expand'),
                        tooltip: 'Expand canvas map',
                        alignment: Alignment.topLeft,
                        padding: const EdgeInsets.only(left: 6, top: 6),
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: widget.onExpand,
                        icon: Container(
                          width: 26,
                          height: 26,
                          decoration: BoxDecoration(
                            color: BrandTokens.of(context).surface.withValues(alpha: 0.94),
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: BrandTokens.of(context).line),
                          ),
                          child: Icon(
                            Icons.open_in_full,
                            size: 15,
                            color: BrandTokens.of(context).ink,
                            semanticLabel: 'Expand canvas map',
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSemiFullscreen(BuildContext context) {
    final panel = CanvasMinimapOverlay.semiFullscreenSize(
      widget.viewportWidth,
      widget.viewportHeight,
    );
    final mapSize = Size(
      panel.width,
      math.max(120.0, panel.height - CanvasMinimapOverlay._semiHeaderHeight),
    );

    return Positioned.fill(
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey('minimap-scrim'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.onCollapse,
              child: ColoredBox(color: Colors.black.withValues(alpha: 0.28)),
            ),
          ),
          Material(
            key: const ValueKey('minimap-expanded-card'),
            color: BrandTokens.of(context).surface,
            surfaceTintColor: Colors.transparent,
            elevation: 8,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: BrandTokens.of(context).line),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: panel.width,
              height: panel.height,
              child: Column(
                children: [
                  SizedBox(
                    height: CanvasMinimapOverlay._semiHeaderHeight,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 16, right: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Canvas map',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: BrandTokens.of(context).ink,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: widget.onFitAll,
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.standard,
                              minimumSize: const Size(56, 48),
                              foregroundColor: BrandTokens.of(context).ink,
                            ),
                            child: const Text('Fit all'),
                          ),
                          TextButton(
                            onPressed: widget.onHome,
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.standard,
                              minimumSize: const Size(56, 48),
                              foregroundColor: BrandTokens.of(context).ink,
                            ),
                            child: const Text('Home'),
                          ),
                          IconButton(
                            key: const ValueKey('minimap-collapse'),
                            tooltip: 'Collapse canvas map',
                            style: IconButton.styleFrom(
                              visualDensity: VisualDensity.standard,
                              minimumSize: const Size(48, 48),
                            ),
                            onPressed: widget.onCollapse,
                            icon: Icon(
                              Icons.close_fullscreen,
                              color: BrandTokens.of(context).ink,
                              semanticLabel: 'Collapse canvas map',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Divider(height: 1, color: BrandTokens.of(context).line),
                  Expanded(
                    child: ColoredBox(
                      color: BrandTokens.of(context).surface,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: _buildMapSurface(
                              key: const ValueKey('minimap-expanded-surface'),
                              size: mapSize,
                              drawPins: false,
                              animateBounce: false,
                            ),
                          ),
                          for (final pin in widget.snapshot.pins)
                            Positioned(
                              left: (pin.nx * mapSize.width - 66)
                                  .clamp(4.0, math.max(4.0, mapSize.width - 136)),
                              top: (pin.ny * mapSize.height - 24)
                                  .clamp(4.0, math.max(4.0, mapSize.height - 52)),
                              child: Tooltip(
                                message: 'Jump to bookmark ${pin.name}',
                                child: Semantics(
                                  button: true,
                                  label: 'Jump to bookmark ${pin.name}',
                                  excludeSemantics: true,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(999),
                                    onTap: () {
                                      widget.onJumpBookmark(pin.bookmarkIndex);
                                      widget.onCollapse();
                                    },
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                                      child: Center(
                                        child: Container(
                                          constraints: const BoxConstraints(maxWidth: 132),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: BrandTokens.of(context).ink,
                                            borderRadius: BorderRadius.circular(999),
                                            boxShadow: [
                                              BoxShadow(
                                                color: BrandTokens.of(context).ink.withValues(alpha: 0.2),
                                                blurRadius: 6,
                                                offset: Offset(0, 2),
                                              ),
                                            ],
                                          ),
                                          child: Text(
                                            pin.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: BrandTokens.of(context).onInk,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MinimapPainter extends CustomPainter {
  const _MinimapPainter({
    required this.snapshot,
    required this.infinitePaperColor,
    required this.highlighterOverlap,
    required this.drawPins,
    required this.compact,
    required this.viewportAspect,
    required this.tokens,
  });

  final core.MinimapSnapshot snapshot;
  final int? infinitePaperColor;
  final HighlighterOverlap highlighterOverlap;
  final bool drawPins;
  final bool compact;
  final double viewportAspect;
  final BrandTokens tokens;

  bool _strokeOnDarkPaper(double nx, double ny) {
    if (infinitePaperColor case final color?) return isDarkPaper(color);
    for (final page in snapshot.pageRects) {
      if (nx >= page.left && nx <= page.right && ny >= page.top && ny <= page.bottom) {
        return isDarkPaper(page.paperColor);
      }
    }
    return false;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    final paperColor = infinitePaperColor;
    final overlayInk = paperColor == null
        ? tokens.ink
        : isDarkPaper(paperColor) ? Colors.white : Colors.black87;
    if (paperColor != null) {
      canvas.drawRect(Offset.zero & size, Paint()..color = Color(paperColor));
    } else if (snapshot.pageRects.isNotEmpty) {
      canvas.drawRect(Offset.zero & size, Paint()..color = tokens.desk);
      for (final page in snapshot.pageRects) {
        final rect = Rect.fromLTRB(
          page.left * size.width,
          page.top * size.height,
          page.right * size.width,
          page.bottom * size.height,
        );
        final dark = isDarkPaper(page.paperColor);
        canvas.drawRect(rect, Paint()..color = Color(page.paperColor));
        canvas.drawRect(
          rect,
          Paint()
            ..color = pageEdgeColor(darkPaper: dark)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8,
        );
      }
    }

    int? layerGroup;
    void closeLayer() {
      if (layerGroup != null) canvas.restore();
      layerGroup = null;
    }

    final minWidth = compact ? 1.25 : 1.6;
    final maxWidth = size.width * 0.18;
    for (final stroke in snapshot.strokes) {
      final pts = stroke.points;
      if (pts.length < 2) continue;
      final width = (stroke.widthNorm * size.width).clamp(minWidth, maxWidth);
      final path = ui.Path()..moveTo(pts[0] * size.width, pts[1] * size.height);
      for (var i = 2; i + 1 < pts.length; i += 2) {
        path.lineTo(pts[i] * size.width, pts[i + 1] * size.height);
      }
      if (pts.length == 2) {
        path.lineTo(pts[0] * size.width, pts[1] * size.height);
      }

      void draw(Paint paint) => canvas.drawPath(
        path,
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );

      final dark = stroke.isHighlighter && _strokeOnDarkPaper(pts[0], pts[1]);
      if (dark) {
        closeLayer();
        canvas.saveLayer(
          Offset.zero & size,
          Paint()..color = Color.fromARGB(highlighterOverlap == HighlighterOverlap.blend ? 96 : 112, 255, 255, 255),
        );
        draw(Paint()..color = Color(stroke.color));
        canvas.restore();
        continue;
      }

      final stacks = stroke.isHighlighter && highlighterOverlap == HighlighterOverlap.darken;
      if (!stacks || layerGroup != stroke.group) closeLayer();
      if (stacks && layerGroup == null) {
        canvas.saveLayer(Offset.zero & size, Paint()..blendMode = BlendMode.multiply);
        layerGroup = stroke.group;
      }
      if (stroke.isHighlighter) {
        draw(Paint()
          ..color = highlighterInk(stroke.color)
          ..blendMode = stacks ? BlendMode.srcOver : BlendMode.darken);
      } else {
        draw(Paint()..color = Color(stroke.color));
      }
    }
    closeLayer();

    if (drawPins) {
      final dotFill = Paint()..color = overlayInk;
      final dotRing = Paint()
        ..color = overlayInk == Colors.white ? Colors.black87 : Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0;
      for (final pin in snapshot.pins) {
        final center = Offset(pin.nx * size.width, pin.ny * size.height);
        canvas.drawCircle(center, 3.0, dotFill);
        canvas.drawCircle(center, 3.0, dotRing);
      }
    }

    final vpL = snapshot.vpLeft * size.width;
    final vpT = snapshot.vpTop * size.height;
    final vpR = snapshot.vpRight * size.width;
    final vpB = snapshot.vpBottom * size.height;
    final spanW = vpR - vpL;
    final spanH = vpB - vpT;
    final double vpW;
    final double vpH;
    if (spanW < 1e-3 && spanH < 1e-3) {
      if (viewportAspect >= 1.0) {
        vpW = 6.0;
        vpH = math.max(2.5, 6.0 / viewportAspect);
      } else {
        vpH = 6.0;
        vpW = math.max(2.5, 6.0 * viewportAspect);
      }
    } else {
      final rawW = math.max(0.5, spanW);
      final rawH = math.max(0.5, spanH);
      final longest = math.max(rawW, rawH);
      final boost = longest < 6.0 ? 6.0 / longest : 1.0;
      vpW = rawW * boost;
      vpH = rawH * boost;
    }
    final vpRect = ui.Rect.fromCenter(
      center: Offset((vpL + vpR) / 2, (vpT + vpB) / 2),
      width: vpW,
      height: vpH,
    );
    if (paperColor == null) {
      canvas.drawRect(vpRect, Paint()..color = overlayInk.withValues(alpha: 0.08));
    }
    canvas.drawRect(
      vpRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = overlayInk,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MinimapPainter oldDelegate) =>
      oldDelegate.snapshot.rev != snapshot.rev ||
      oldDelegate.infinitePaperColor != infinitePaperColor ||
      oldDelegate.highlighterOverlap != highlighterOverlap ||
      oldDelegate.drawPins != drawPins ||
      oldDelegate.tokens != tokens ||
      oldDelegate.compact != compact ||
      oldDelegate.viewportAspect != viewportAspect;
}
