import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas/render/flutter_presenter.dart' show highlighterInk;
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' show MinimapPageRect, MinimapPin, MinimapSnapshot, MinimapUpdate;
import '../canvas/render/paper_painter.dart' show isDarkPaper, pageEdgeColor;
import '../theme/brand.dart';

/// Corner minimap card and expandable Canvas map.
class CanvasMinimapOverlay extends StatefulWidget {
  const CanvasMinimapOverlay({
    super.key,
    required this.viewportWidth,
    required this.viewportHeight,
    required this.corner,
    required this.insets,
    required this.snapshot,
    this.inkScale = 1.0,
    this.inkDx = 0.0,
    this.inkDy = 0.0,
    this.onRefineInk,
    required this.infinitePaperColor,
    this.highlighterOverlap = HighlighterOverlap.blend,
    required this.expanded,
    required this.onBeginNavigation,
    required this.onJumpNormalized,
    required this.onEndNavigation,
    required this.onExpand,
    required this.onCollapse,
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
  final Alignment corner;
  final EdgeInsets insets;
  final MinimapSnapshot snapshot;
  final double inkScale;
  final double inkDx;
  final double inkDy;
  final VoidCallback? onRefineInk;
  final int? infinitePaperColor;
  final HighlighterOverlap highlighterOverlap;
  final bool expanded;
  final VoidCallback onBeginNavigation;
  final void Function(double nx, double ny) onJumpNormalized;
  final VoidCallback onEndNavigation;
  final VoidCallback onExpand;
  final VoidCallback onCollapse;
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
  Timer? _inkSettleTimer;
  int? _activePointer;
  bool _dragging = false;
  MinimapSnapshot? _inkBase;
  Size? _inkBaseSize;
  BigInt? _lastScaledRev;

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
    _inkSettleTimer?.cancel();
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

  void _scheduleInkRefine() {
    if (_lastScaledRev == widget.snapshot.rev && (_inkSettleTimer?.isActive ?? false)) return;
    _lastScaledRev = widget.snapshot.rev;
    _inkSettleTimer?.cancel();
    _inkSettleTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted) return;
      _lastScaledRev = null;
      if ((widget.inkScale - 1.0).abs() > 1e-5 && widget.onRefineInk != null) {
        widget.onRefineInk!();
      } else if (!identical(_inkBase, widget.snapshot)) {
        setState(() {
          _inkBase = widget.snapshot;
        });
      }
    });
  }

  Widget _buildMapSurface({
    required Key key,
    required Size size,
    required bool drawPins,
    required bool animateBounce,
  }) {
    final hasExplicitTransform = (widget.inkScale - 1.0).abs() > 1e-5 ||
        widget.inkDx.abs() > 1e-5 ||
        widget.inkDy.abs() > 1e-5;
    _InkTransform transform;
    if (_inkBase == null || _inkBaseSize != size) {
      _inkBase = widget.snapshot;
      _inkBaseSize = size;
      _inkSettleTimer?.cancel();
      _lastScaledRev = null;
      transform = (scale: widget.inkScale, dx: widget.inkDx, dy: widget.inkDy);
    } else if (identical(_inkBase!.strokes, widget.snapshot.strokes)) {
      transform = (scale: widget.inkScale, dx: widget.inkDx, dy: widget.inkDy);
    } else if (hasExplicitTransform) {
      _inkBase = widget.snapshot;
      _inkSettleTimer?.cancel();
      _lastScaledRev = null;
      transform = (scale: widget.inkScale, dx: widget.inkDx, dy: widget.inkDy);
    } else {
      final inferred = _inkTransform(_inkBase!, widget.snapshot);
      if (inferred == null) {
        _inkBase = widget.snapshot;
        _inkSettleTimer?.cancel();
        _lastScaledRev = null;
        transform = (scale: 1.0, dx: 0.0, dy: 0.0);
      } else {
        transform = inferred;
      }
    }
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final Matrix4 matrix;
    if ((transform.scale - 1.0).abs() <= 1e-5 && transform.dx == 0.0 && transform.dy == 0.0) {
      _inkSettleTimer?.cancel();
      _lastScaledRev = null;
      matrix = Matrix4.identity();
    } else if ((transform.scale - 1.0).abs() <= 1e-5) {
      _inkSettleTimer?.cancel();
      _lastScaledRev = null;
      final ox = (transform.dx * size.width * ratio).roundToDouble() / ratio;
      final oy = (transform.dy * size.height * ratio).roundToDouble() / ratio;
      matrix = Matrix4.translationValues(ox, oy, 0);
    } else {
      _scheduleInkRefine();
      matrix = Matrix4.diagonal3Values(transform.scale, transform.scale, 1)
        ..setTranslationRaw(transform.dx * size.width, transform.dy * size.height, 0);
    }
    _MinimapPainter layer(_MinimapLayer layer, MinimapSnapshot snapshot) => _MinimapPainter(
          layer: layer,
          tokens: BrandTokens.of(context),
          snapshot: snapshot,
          infinitePaperColor: widget.infinitePaperColor,
          highlighterOverlap: widget.highlighterOverlap,
          drawPins: drawPins,
          compact: animateBounce,
          viewportAspect: widget.viewportWidth / math.max(1.0, widget.viewportHeight),
        );
    return Listener(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _handlePointerDown(e, size, animateBounce: animateBounce),
      onPointerMove: (e) => _handlePointerMove(e, size),
      onPointerUp: (e) => _handlePointerDone(e, animateBounce: animateBounce),
      onPointerCancel: (e) => _handlePointerDone(e, animateBounce: animateBounce),
      child: RepaintBoundary(child: CustomPaint(
        painter: layer(_MinimapLayer.paper, widget.snapshot),
        foregroundPainter: layer(_MinimapLayer.screenBox, widget.snapshot),
        child: ClipRect(child: Transform(
          transform: matrix,
          child: RepaintBoundary(child: CustomPaint(painter: layer(_MinimapLayer.ink, _inkBase!))),
        )),
      )),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.expanded) {
      return _buildSemiFullscreen(context);
    }
    final cardSize = CanvasMinimapOverlay.compactSizeForWidth(widget.viewportWidth);
    final left = widget.corner.x < 0;
    final top = widget.corner.y < 0;

    return Positioned(
      left: left ? widget.insets.left + 6 : null,
      right: left ? null : widget.insets.right + 6,
      top: top ? widget.insets.top + 6 : null,
      bottom: top ? null : widget.insets.bottom + 6,
      child: ScaleTransition(
        key: const ValueKey('minimap-bounce-scale'),
        scale: _scale,
        alignment: widget.corner,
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

enum _MinimapLayer { paper, ink, screenBox }

class _MinimapPainter extends CustomPainter {
  const _MinimapPainter({
    required this.layer,
    required this.snapshot,
    required this.infinitePaperColor,
    required this.highlighterOverlap,
    required this.drawPins,
    required this.compact,
    required this.viewportAspect,
    required this.tokens,
  });

  final _MinimapLayer layer;
  final MinimapSnapshot snapshot;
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
    if (layer == _MinimapLayer.screenBox) {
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
      _paintViewport(canvas, size, paperColor, overlayInk);
      canvas.restore();
      return;
    }
    if (layer == _MinimapLayer.paper) {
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
      canvas.restore();
      return;
    }

    int? layerGroup;
    void closeLayer() {
      if (layerGroup != null) canvas.restore();
      layerGroup = null;
    }

    void drawPath(ui.Path path, double width, Paint paint) => canvas.drawPath(
      path,
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

    ui.Path? run;
    var runColor = 0;
    var runWidth = 0.0;
    void drawRun() {
      if (run case final path?) drawPath(path, runWidth, Paint()..color = Color(runColor));
      run = null;
    }

    final minWidth = compact ? 1.25 : 1.6;
    final maxWidth = size.width * 0.18;
    for (final stroke in snapshot.strokes) {
      final pts = stroke.points;
      if (pts.length < 2) continue;
      final width = (stroke.widthNorm * size.width).clamp(minWidth, maxWidth);
      final opaque = !stroke.isHighlighter && stroke.color >>> 24 == 0xFF;
      if (!opaque || runColor != stroke.color || runWidth != width) drawRun();
      final path = opaque ? (run ??= ui.Path()) : ui.Path();
      path.moveTo(pts[0] * size.width, pts[1] * size.height);
      for (var i = 2; i + 1 < pts.length; i += 2) {
        path.lineTo(pts[i] * size.width, pts[i + 1] * size.height);
      }
      if (pts.length == 2) {
        path.lineTo(pts[0] * size.width, pts[1] * size.height);
      }
      if (opaque) {
        closeLayer();
        runColor = stroke.color;
        runWidth = width;
        continue;
      }

      void draw(Paint paint) => drawPath(path, width, paint);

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
    drawRun();
    closeLayer();

    canvas.restore();
  }

  void _paintViewport(Canvas canvas, Size size, int? paperColor, Color overlayInk) {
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
  }

  @override
  bool shouldRepaint(_MinimapPainter oldDelegate) =>
      switch (layer) {
        _MinimapLayer.paper => oldDelegate.snapshot.pageRects.isEmpty != snapshot.pageRects.isEmpty ||
            (snapshot.pageRects.isNotEmpty && oldDelegate.snapshot.rev != snapshot.rev),
        _MinimapLayer.ink => !identical(oldDelegate.snapshot, snapshot),
        _MinimapLayer.screenBox => oldDelegate.snapshot.rev != snapshot.rev,
      } ||
      oldDelegate.infinitePaperColor != infinitePaperColor ||
      oldDelegate.highlighterOverlap != highlighterOverlap ||
      oldDelegate.drawPins != drawPins ||
      oldDelegate.tokens != tokens ||
      oldDelegate.compact != compact ||
      oldDelegate.viewportAspect != viewportAspect;
}

typedef _InkTransform = ({double scale, double dx, double dy});

_InkTransform? _inkTransform(MinimapSnapshot from, MinimapSnapshot to) {
  if (identical(from, to)) return (scale: 1.0, dx: 0.0, dy: 0.0);
  if (identical(from.strokes, to.strokes) &&
      identical(from.pins, to.pins) &&
      identical(from.pageRects, to.pageRects)) {
    return (scale: 1.0, dx: 0.0, dy: 0.0);
  }
  if (from.strokes.length != to.strokes.length || from.pins.length != to.pins.length ||
      from.pageRects.length != to.pageRects.length) {
    return null;
  }

  var fMinX = double.infinity, fMaxX = double.negativeInfinity;
  var fMinY = double.infinity, fMaxY = double.negativeInfinity;
  var tMinX = double.infinity, tMaxX = double.negativeInfinity;
  var tMinY = double.infinity, tMaxY = double.negativeInfinity;

  void include(double fx, double fy, double tx, double ty) {
    if (fx < fMinX) fMinX = fx;
    if (fx > fMaxX) fMaxX = fx;
    if (fy < fMinY) fMinY = fy;
    if (fy > fMaxY) fMaxY = fy;
    if (tx < tMinX) tMinX = tx;
    if (tx > tMaxX) tMaxX = tx;
    if (ty < tMinY) tMinY = ty;
    if (ty > tMaxY) tMaxY = ty;
  }

  for (var i = 0; i < from.strokes.length; i++) {
    final (s, t) = (from.strokes[i], to.strokes[i]);
    if (s.color != t.color || s.isHighlighter != t.isHighlighter ||
        s.group != t.group || s.points.length != t.points.length) {
      return null;
    }
    for (var j = 0; j + 1 < s.points.length; j += 2) {
      include(s.points[j], s.points[j + 1], t.points[j], t.points[j + 1]);
    }
  }
  for (var i = 0; i < from.pins.length; i++) {
    final (p, q) = (from.pins[i], to.pins[i]);
    if (p.bookmarkIndex != q.bookmarkIndex || p.name != q.name) return null;
    include(p.nx, p.ny, q.nx, q.ny);
  }
  for (var i = 0; i < from.pageRects.length; i++) {
    final (p, q) = (from.pageRects[i], to.pageRects[i]);
    if (p.paperColor != q.paperColor) return null;
    include(p.left, p.top, q.left, q.top);
    include(p.right, p.bottom, q.right, q.bottom);
  }

  if (!fMinX.isFinite) return (scale: 1.0, dx: 0.0, dy: 0.0);
  if (!tMinX.isFinite || !tMaxX.isFinite || !tMinY.isFinite || !tMaxY.isFinite) return null;
  if (fMinX < 0.0 || fMaxX > 1.0 || fMinY < 0.0 || fMaxY > 1.0) return null;

  final fSpanX = fMaxX - fMinX;
  final fSpanY = fMaxY - fMinY;
  final double scale;
  if (fSpanX >= fSpanY && fSpanX >= 1e-4) {
    scale = (tMaxX - tMinX) / fSpanX;
  } else if (fSpanY >= 1e-4) {
    scale = (tMaxY - tMinY) / fSpanY;
  } else {
    scale = 1.0;
  }
  if (!scale.isFinite || scale < 0.8 || scale > 1.25) return null;

  final dx = tMinX - fMinX * scale;
  final dy = tMinY - fMinY * scale;
  if (!dx.isFinite || !dy.isFinite) return null;

  final eps = (scale - 1.0).abs() <= 1e-5 ? 1e-5 : 1e-4;
  bool match(double a, double b, double offset) => (b - (a * scale + offset)).abs() <= eps;

  for (var i = 0; i < from.strokes.length; i++) {
    final (s, t) = (from.strokes[i], to.strokes[i]);
    if ((t.widthNorm - s.widthNorm * scale).abs() > eps) return null;
    for (var j = 0; j + 1 < s.points.length; j += 2) {
      if (!match(s.points[j], t.points[j], dx) || !match(s.points[j + 1], t.points[j + 1], dy)) {
        return null;
      }
    }
  }
  for (var i = 0; i < from.pins.length; i++) {
    final (p, q) = (from.pins[i], to.pins[i]);
    if (!match(p.nx, q.nx, dx) || !match(p.ny, q.ny, dy)) return null;
  }
  for (var i = 0; i < from.pageRects.length; i++) {
    final (p, q) = (from.pageRects[i], to.pageRects[i]);
    if (!match(p.left, q.left, dx) || !match(p.right, q.right, dx) ||
        !match(p.top, q.top, dy) || !match(p.bottom, q.bottom, dy)) {
      return null;
    }
  }
  return (scale: scale, dx: dx, dy: dy);
}

/// The last minimap snapshot, taken again only when its key, the view and the minimap's shape,
/// changed.
class MinimapSnapshots {
  MinimapSnapshot? _baseSnapshot;
  MinimapSnapshot? _snapshot;
  Object? _key;
  BigInt _inkRev = BigInt.zero;
  double inkScale = 1.0;
  double inkDx = 0.0;
  double inkDy = 0.0;

  MinimapSnapshot take(Object key, MinimapSnapshot Function() snapshot) {
    final last = _snapshot;
    if (last != null && _key == key) return last;
    _key = key;
    _inkRev = BigInt.zero;
    inkScale = 1.0;
    inkDx = 0.0;
    inkDy = 0.0;
    final full = snapshot();
    _baseSnapshot = full;
    return _snapshot = full;
  }

  MinimapSnapshot takeUpdate(Object key, MinimapUpdate Function(BigInt knownInkRev) update) {
    final last = _snapshot;
    if (last != null && _key == key) return last;
    _key = key;
    final res = update(_baseSnapshot == null ? BigInt.zero : _inkRev);
    _inkRev = res.inkRev;
    inkScale = res.inkScale;
    inkDx = res.inkDx;
    inkDy = res.inkDy;
    if (res.snapshot case final full?) {
      _baseSnapshot = full;
      return _snapshot = full;
    }
    final base = _baseSnapshot!;
    final identity = inkScale == 1.0 && inkDx == 0.0 && inkDy == 0.0;
    final pins = (identity || base.pins.isEmpty)
        ? base.pins
        : [
            for (final p in base.pins)
              if (p.nx * inkScale + inkDx >= -0.05 &&
                  p.nx * inkScale + inkDx <= 1.05 &&
                  p.ny * inkScale + inkDy >= -0.05 &&
                  p.ny * inkScale + inkDy <= 1.05)
                MinimapPin(
                  bookmarkIndex: p.bookmarkIndex,
                  name: p.name,
                  nx: (p.nx * inkScale + inkDx).clamp(0.0, 1.0),
                  ny: (p.ny * inkScale + inkDy).clamp(0.0, 1.0),
                ),
          ];
    final pageRects = (identity || base.pageRects.isEmpty)
        ? base.pageRects
        : [
            for (final r in base.pageRects)
              MinimapPageRect(
                left: r.left * inkScale + inkDx,
                top: r.top * inkScale + inkDy,
                right: r.right * inkScale + inkDx,
                bottom: r.bottom * inkScale + inkDy,
                paperColor: r.paperColor,
              ),
          ];
    return _snapshot = MinimapSnapshot(
      rev: res.rev,
      strokes: base.strokes,
      pins: pins,
      vpLeft: res.vpLeft,
      vpTop: res.vpTop,
      vpRight: res.vpRight,
      vpBottom: res.vpBottom,
      hasInk: base.hasInk,
      canViewBack: res.canViewBack,
      pageRects: pageRects,
    );
  }

  void invalidateInk() {
    _key = null;
    _inkRev = BigInt.zero;
    inkScale = 1.0;
    inkDx = 0.0;
    inkDy = 0.0;
  }

  void clear() {
    _baseSnapshot = null;
    _snapshot = null;
    invalidateInk();
  }
}
