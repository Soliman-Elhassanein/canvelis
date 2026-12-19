import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show SelectMode;
import 'canvas_dock.dart';

/// Screen-pixel diameter matching the core's `ERASER_RADIUS_PX` (8.0 px).
const double eraserCursorDiameterPx = 16.0;

/// Method channel implemented by desktop runners that support native bitmap cursors.
const MethodChannel canvasCursorChannel = MethodChannel('canvelis/cursor');

const double _selectionCursorSizePx = 24.0;
const Offset _selectionHotspot = Offset(12.0, 12.0);
const double _minBrushRadiusPx = 2.5;
const int _maxBitmapCacheEntries = 24;

/// Tool cursor variants rendered over the canvas.
enum CanvasCursorKind { brush, selectLasso, selectRectangle }

/// Straight-alpha RGBA bitmap cursor descriptor passed to native runners.
class CursorBitmap {
  const CursorBitmap({
    required this.bytes,
    required this.width,
    required this.height,
    required this.hotX,
    required this.hotY,
    required this.scale,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final double hotX;
  final double hotY;
  final int scale;
}

/// Tracks whether the current platform uses a software fallback overlay for canvas cursors.
class NativeCanvasCursor {
  NativeCanvasCursor._();

  static final ValueNotifier<bool> fallbackActive = ValueNotifier<bool>(false);
  static bool? _supported;
  static int _generation = 0;
  static final Map<(CanvasCursorKind, int, int), CursorBitmap> _bitmapCache = {};

  @visibleForTesting
  static void debugReset() {
    _supported = null;
    _generation = 0;
    fallbackActive.value = false;
    _bitmapCache.clear();
  }
}

/// Native OS cursor backed by an anti-aliased RGBA surface with an automatic software fallback.
@immutable
class CanvasImageCursor extends MouseCursor {
  CanvasImageCursor.brush({required double diameter, int scale = 1})
      : kind = CanvasCursorKind.brush,
        diameter = _quantizeDiameter(diameter),
        scale = scale.clamp(1, 4);

  CanvasImageCursor.select(SelectMode mode, {int scale = 1})
      : kind = mode == SelectMode.lasso
            ? CanvasCursorKind.selectLasso
            : CanvasCursorKind.selectRectangle,
        diameter = 0.0,
        scale = scale.clamp(1, 4);

  final CanvasCursorKind kind;
  final double diameter;
  final int scale;

  static double _quantizeDiameter(double raw) {
    if (!raw.isFinite || raw <= 0) return _minBrushRadiusPx * 2.0;
    return (raw * 2.0).round() / 2.0;
  }

  @override
  String get debugDescription =>
      'CanvasImageCursor(${kind.name}, diameter: $diameter, scale: $scale)';

  @override
  MouseCursorSession createSession(int device) => _CanvasImageCursorSession(this, device);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CanvasImageCursor &&
          other.kind == kind &&
          other.diameter == diameter &&
          other.scale == scale;

  @override
  int get hashCode => Object.hash(kind, diameter, scale);
}

class _CanvasImageCursorSession extends MouseCursorSession {
  _CanvasImageCursorSession(CanvasImageCursor super.cursor, super.device);

  @override
  CanvasImageCursor get cursor => super.cursor as CanvasImageCursor;

  bool _disposed = false;

  static bool get _platformSupportsNativeCursor =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.android);

  @override
  Future<void> activate() async {
    final token = ++NativeCanvasCursor._generation;
    if (!_platformSupportsNativeCursor || NativeCanvasCursor._supported == false) {
      NativeCanvasCursor.fallbackActive.value = true;
      await _hideSystemCursor();
      return;
    }
    final bmp = rasterizeCanvasCursor(
      cursor.kind,
      diameter: cursor.diameter,
      scale: cursor.scale,
    );
    var applied = false;
    try {
      applied = (await canvasCursorChannel.invokeMethod<bool>('setImageCursor', <String, Object>{
            'bytes': bmp.bytes,
            'width': bmp.width,
            'height': bmp.height,
            'hotX': bmp.hotX,
            'hotY': bmp.hotY,
            'scale': bmp.scale.toDouble(),
          })) ==
          true;
    } on MissingPluginException {
      applied = false;
    } on PlatformException {
      applied = false;
    }
    if (applied) {
      NativeCanvasCursor._supported = true;
      NativeCanvasCursor.fallbackActive.value = false;
      if (_disposed && token == NativeCanvasCursor._generation) {
        unawaited(_resetNativeCursor());
      }
      return;
    }
    NativeCanvasCursor._supported = false;
    NativeCanvasCursor.fallbackActive.value = true;
    if (!_disposed && token == NativeCanvasCursor._generation) {
      await _hideSystemCursor();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (NativeCanvasCursor._supported == true) {
      unawaited(_resetNativeCursor());
    }
  }

  Future<void> _hideSystemCursor() {
    return SystemChannels.mouseCursor.invokeMethod<void>(
      'activateSystemCursor',
      <String, dynamic>{'device': device, 'kind': 'none'},
    ).catchError((Object _) {});
  }

  static Future<void> _resetNativeCursor() {
    return canvasCursorChannel.invokeMethod<void>('resetCursor').catchError((Object _) {});
  }
}

class _SelectionGeometry {
  const _SelectionGeometry({required this.polylines, required this.cornerRects});

  final List<List<Offset>> polylines;
  final List<Rect> cornerRects;
}

final _SelectionGeometry _lassoGeometry = _buildLassoGeometry();
final _SelectionGeometry _rectangleGeometry = _buildRectangleGeometry();

_SelectionGeometry _selectionGeometry(CanvasCursorKind kind) =>
    kind == CanvasCursorKind.selectLasso ? _lassoGeometry : _rectangleGeometry;

List<List<Offset>> _dashedPolylines(Path path, {required double dash, required double gap}) {
  final polylines = <List<Offset>>[];
  for (final metric in path.computeMetrics()) {
    for (var start = 0.0; start < metric.length; start += dash + gap) {
      final end = math.min(start + dash, metric.length);
      final span = end - start;
      if (span <= 0.1) continue;
      final steps = math.max(1, (span / 0.8).ceil());
      final pts = <Offset>[];
      for (var i = 0; i <= steps; i++) {
        final tangent = metric.getTangentForOffset(start + span * i / steps);
        if (tangent != null) pts.add(tangent.position);
      }
      if (pts.length >= 2) polylines.add(pts);
    }
  }
  return polylines;
}

_SelectionGeometry _buildLassoGeometry() {
  final raw = DockToolPainter.lasso;
  final bounds = raw.getBounds();
  final scale = 17.5 / math.max(bounds.width, bounds.height);
  final tx = _selectionHotspot.dx - bounds.center.dx * scale;
  final ty = _selectionHotspot.dy - bounds.center.dy * scale;
  final mapped = raw.transform(Float64List.fromList([
    scale, 0, 0, 0,
    0, scale, 0, 0,
    0, 0, 1, 0,
    tx, ty, 0, 1,
  ]));
  return _SelectionGeometry(
    polylines: _dashedPolylines(mapped, dash: 3.0, gap: 2.2),
    cornerRects: const [],
  );
}

_SelectionGeometry _buildRectangleGeometry() {
  const rect = Rect.fromLTWH(4.5, 5.5, 15.0, 13.0);
  const cornerSide = 3.4;
  return _SelectionGeometry(
    polylines: _dashedPolylines(Path()..addRect(rect), dash: 3.0, gap: 2.0),
    cornerRects: [
      for (final c in [rect.topLeft, rect.topRight, rect.bottomRight, rect.bottomLeft])
        Rect.fromCenter(center: c, width: cornerSide, height: cornerSide),
    ],
  );
}

/// Synchronously rasterizes a contrast cursor bitmap into straight RGBA bytes.
CursorBitmap rasterizeCanvasCursor(
  CanvasCursorKind kind, {
  double diameter = 0.0,
  int scale = 1,
}) {
  final clampedScale = scale.clamp(1, 4);
  final quantizedHalfPx = kind == CanvasCursorKind.brush
      ? math.max(1, (CanvasImageCursor._quantizeDiameter(diameter) * 2.0).round())
      : 0;
  final cacheKey = (kind, quantizedHalfPx, clampedScale);
  final cached = NativeCanvasCursor._bitmapCache.remove(cacheKey);
  if (cached != null) {
    NativeCanvasCursor._bitmapCache[cacheKey] = cached;
    return cached;
  }

  final bitmap = switch (kind) {
    CanvasCursorKind.brush => _rasterizeBrush(quantizedHalfPx / 2.0, clampedScale),
    CanvasCursorKind.selectLasso ||
    CanvasCursorKind.selectRectangle =>
      _rasterizeSelection(kind, clampedScale),
  };

  if (NativeCanvasCursor._bitmapCache.length >= _maxBitmapCacheEntries) {
    NativeCanvasCursor._bitmapCache.remove(NativeCanvasCursor._bitmapCache.keys.first);
  }
  NativeCanvasCursor._bitmapCache[cacheKey] = bitmap;
  return bitmap;
}

double _hypot(double x, double y) => math.sqrt(x * x + y * y);

CursorBitmap _rasterizeBrush(double diameter, int scale) {
  final radius = math.max(diameter / 2.0, _minBrushRadiusPx);
  var logicalSide = (radius * 2.0 + 6.0).ceil();
  if (logicalSide.isOdd) logicalSide += 1;
  final pxSide = logicalSide * scale;
  final hot = logicalSide / 2.0;
  final rgba = Uint8List(pxSide * pxSide * 4);
  final outerR = radius + 0.5;
  final innerR = radius - 0.5;

  for (var py = 0; py < pxSide; py++) {
    final ly = (py + 0.5) / scale - hot;
    for (var px = 0; px < pxSide; px++) {
      final lx = (px + 0.5) / scale - hot;
      final d = _hypot(lx, ly);
      final whiteCov = (1.0 - (d - outerR).abs()).clamp(0.0, 1.0) * 0.90;
      final blackCov = (1.0 - (d - innerR).abs()).clamp(0.0, 1.0) * 0.85;
      final idx = (py * pxSide + px) * 4;
      if (whiteCov > 0) _srcOverPixel(rgba, idx, 255, 255, 255, whiteCov);
      if (blackCov > 0) _srcOverPixel(rgba, idx, 0, 0, 0, blackCov);
    }
  }

  return CursorBitmap(
    bytes: rgba,
    width: pxSide,
    height: pxSide,
    hotX: hot,
    hotY: hot,
    scale: scale,
  );
}

CursorBitmap _rasterizeSelection(CanvasCursorKind kind, int scale) {
  final logicalSide = _selectionCursorSizePx.toInt();
  final pxSide = logicalSide * scale;
  final maskWhite = Float32List(pxSide * pxSide);
  final maskBlack = Float32List(pxSide * pxSide);
  final geo = _selectionGeometry(kind);

  void accumulatePolylines(Float32List mask, double halfWidth) {
    for (final poly in geo.polylines) {
      for (var i = 0; i + 1 < poly.length; i++) {
        _addSegmentMask(mask, pxSide, scale, poly[i], poly[i + 1], halfWidth);
      }
    }
  }

  accumulatePolylines(maskWhite, 1.6);
  accumulatePolylines(maskBlack, 0.75);
  _addCircleMask(maskWhite, pxSide, scale, _selectionHotspot, 1.6);
  _addCircleMask(maskBlack, pxSide, scale, _selectionHotspot, 0.9);

  final rgba = Uint8List(pxSide * pxSide * 4);
  for (var i = 0; i < pxSide * pxSide; i++) {
    final idx = i * 4;
    final wc = maskWhite[i] * 0.92;
    if (wc > 0) _srcOverPixel(rgba, idx, 255, 255, 255, wc);
    final bc = maskBlack[i] * 0.92;
    if (bc > 0) _srcOverPixel(rgba, idx, 0, 0, 0, bc);
  }
  for (final rect in geo.cornerRects) {
    _paintCornerRect(rgba, pxSide, scale, rect);
  }

  return CursorBitmap(
    bytes: rgba,
    width: pxSide,
    height: pxSide,
    hotX: _selectionHotspot.dx,
    hotY: _selectionHotspot.dy,
    scale: scale,
  );
}

void _addSegmentMask(
  Float32List mask,
  int pxSide,
  int scale,
  Offset a,
  Offset b,
  double halfWidth,
) {
  final pad = halfWidth + 1.0;
  final x0 = math.max(0, ((math.min(a.dx, b.dx) - pad) * scale).floor());
  final x1 = math.min(pxSide - 1, ((math.max(a.dx, b.dx) + pad) * scale).ceil());
  final y0 = math.max(0, ((math.min(a.dy, b.dy) - pad) * scale).floor());
  final y1 = math.min(pxSide - 1, ((math.max(a.dy, b.dy) + pad) * scale).ceil());
  final dx = b.dx - a.dx;
  final dy = b.dy - a.dy;
  final len2 = dx * dx + dy * dy;

  for (var py = y0; py <= y1; py++) {
    final ly = (py + 0.5) / scale;
    for (var px = x0; px <= x1; px++) {
      final lx = (px + 0.5) / scale;
      final t = len2 <= 1e-8 ? 0.0 : (((lx - a.dx) * dx + (ly - a.dy) * dy) / len2).clamp(0.0, 1.0);
      final dist = _hypot(lx - (a.dx + dx * t), ly - (a.dy + dy * t));
      final cov = (halfWidth + 0.5 - dist).clamp(0.0, 1.0);
      final idx = py * pxSide + px;
      if (cov > mask[idx]) mask[idx] = cov;
    }
  }
}

void _addCircleMask(
  Float32List mask,
  int pxSide,
  int scale,
  Offset center,
  double radius,
) {
  final pad = radius + 1.0;
  final x0 = math.max(0, ((center.dx - pad) * scale).floor());
  final x1 = math.min(pxSide - 1, ((center.dx + pad) * scale).ceil());
  final y0 = math.max(0, ((center.dy - pad) * scale).floor());
  final y1 = math.min(pxSide - 1, ((center.dy + pad) * scale).ceil());

  for (var py = y0; py <= y1; py++) {
    final ly = (py + 0.5) / scale - center.dy;
    for (var px = x0; px <= x1; px++) {
      final lx = (px + 0.5) / scale - center.dx;
      final cov = (radius + 0.5 - _hypot(lx, ly)).clamp(0.0, 1.0);
      final idx = py * pxSide + px;
      if (cov > mask[idx]) mask[idx] = cov;
    }
  }
}

double _rectSdf(double lx, double ly, Rect rect) {
  final halfW = rect.width / 2.0;
  final halfH = rect.height / 2.0;
  final c = rect.center;
  final dx = (lx - c.dx).abs() - halfW;
  final dy = (ly - c.dy).abs() - halfH;
  if (dx > 0 && dy > 0) return _hypot(dx, dy);
  return math.max(dx, dy);
}

void _paintCornerRect(Uint8List rgba, int pxSide, int scale, Rect rect) {
  const borderHalf = 0.55;
  final pad = borderHalf + 1.0;
  final x0 = math.max(0, ((rect.left - pad) * scale).floor());
  final x1 = math.min(pxSide - 1, ((rect.right + pad) * scale).ceil());
  final y0 = math.max(0, ((rect.top - pad) * scale).floor());
  final y1 = math.min(pxSide - 1, ((rect.bottom + pad) * scale).ceil());

  for (var py = y0; py <= y1; py++) {
    final ly = (py + 0.5) / scale;
    for (var px = x0; px <= x1; px++) {
      final lx = (px + 0.5) / scale;
      final sdf = _rectSdf(lx, ly, rect);
      final idx = (py * pxSide + px) * 4;
      final fillCov = (0.5 - sdf).clamp(0.0, 1.0) * 0.92;
      if (fillCov > 0) _srcOverPixel(rgba, idx, 255, 255, 255, fillCov);
      final strokeCov = (borderHalf + 0.5 - sdf.abs()).clamp(0.0, 1.0) * 0.92;
      if (strokeCov > 0) _srcOverPixel(rgba, idx, 0, 0, 0, strokeCov);
    }
  }
}

void _srcOverPixel(Uint8List rgba, int idx, int sr, int sg, int sb, double sa) {
  if (sa <= 0) return;
  final da = rgba[idx + 3] / 255.0;
  final outA = sa + da * (1.0 - sa);
  if (outA <= 0) return;
  final dr = rgba[idx + 0].toDouble();
  final dg = rgba[idx + 1].toDouble();
  final db = rgba[idx + 2].toDouble();
  final invSa = 1.0 - sa;
  rgba[idx + 0] = ((sr * sa + dr * da * invSa) / outA).round().clamp(0, 255);
  rgba[idx + 1] = ((sg * sa + dg * da * invSa) / outA).round().clamp(0, 255);
  rgba[idx + 2] = ((sb * sa + db * da * invSa) / outA).round().clamp(0, 255);
  rgba[idx + 3] = (outA * 255.0).round().clamp(0, 255);
}

/// Software cursor overlay used only on runners that do not support [CanvasImageCursor].
class BrushCursorOverlay extends StatelessWidget {
  const BrushCursorOverlay({
    super.key,
    required this.position,
    required this.kind,
    required this.diameter,
    required this.visible,
  });

  final ValueListenable<Offset?> position;
  final CanvasCursorKind? kind;
  final double diameter;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: NativeCanvasCursor.fallbackActive,
      builder: (context, fallback, _) {
        final activeKind = kind;
        if (!fallback || !visible || activeKind == null) {
          return const SizedBox.shrink();
        }
        return RepaintBoundary(
          child: IgnorePointer(
            child: CustomPaint(
              painter: _BrushCursorPainter(
                position: position,
                kind: activeKind,
                diameter: diameter,
              ),
              child: const SizedBox.expand(),
            ),
          ),
        );
      },
    );
  }
}

class _BrushCursorPainter extends CustomPainter {
  _BrushCursorPainter({
    required this.position,
    required this.kind,
    required this.diameter,
  }) : super(repaint: position);

  final ValueListenable<Offset?> position;
  final CanvasCursorKind kind;
  final double diameter;

  @override
  void paint(Canvas canvas, Size size) {
    final pos = position.value;
    if (pos == null) return;
    if (kind == CanvasCursorKind.brush) {
      final radius = math.max(diameter / 2.0, _minBrushRadiusPx);
      canvas.drawCircle(
        pos,
        radius + 0.5,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.9)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..isAntiAlias = true,
      );
      canvas.drawCircle(
        pos,
        radius - 0.5,
        Paint()
          ..color = Colors.black.withValues(alpha: 0.85)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..isAntiAlias = true,
      );
      return;
    }

    canvas.save();
    canvas.translate(pos.dx - _selectionHotspot.dx, pos.dy - _selectionHotspot.dy);
    final geo = _selectionGeometry(kind);
    final halo = Paint()
      ..color = Colors.white.withValues(alpha: 0.92)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    final coreStroke = Paint()
      ..color = Colors.black.withValues(alpha: 0.92)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    for (final paint in [halo, coreStroke]) {
      for (final poly in geo.polylines) {
        final path = Path()..addPolygon(poly, false);
        canvas.drawPath(path, paint);
      }
    }
    canvas.drawCircle(_selectionHotspot, 1.6, Paint()..color = Colors.white.withValues(alpha: 0.92));
    canvas.drawCircle(_selectionHotspot, 0.9, Paint()..color = Colors.black.withValues(alpha: 0.92));

    if (geo.cornerRects.isNotEmpty) {
      final fill = Paint()..color = Colors.white.withValues(alpha: 0.92);
      final border = Paint()
        ..color = Colors.black.withValues(alpha: 0.92)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..isAntiAlias = true;
      for (final rect in geo.cornerRects) {
        canvas.drawRect(rect, fill);
        canvas.drawRect(rect, border);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BrushCursorPainter oldDelegate) =>
      oldDelegate.position != position ||
      oldDelegate.kind != kind ||
      oldDelegate.diameter != diameter;
}

/// The canvas's mouse cursor, and the cursor drawn over the canvas for it when there is one: none
/// while an overlay is open, a closed hand while panning, an open hand for the hand tool, then the
/// select cursor while [selecting] and the brush cursor of [brushDiameter] for a [brush] tool.
({CanvasCursorKind? kind, MouseCursor cursor}) canvasCursorFor({
  required bool overlayOpen,
  required bool grabbing,
  required bool hand,
  required bool selecting,
  required SelectMode selectMode,
  required bool brush,
  required double brushDiameter,
  required int scale,
}) {
  if (overlayOpen) return (kind: null, cursor: MouseCursor.defer);
  if (grabbing) return (kind: null, cursor: SystemMouseCursors.grabbing);
  if (hand) return (kind: null, cursor: SystemMouseCursors.grab);
  if (selecting) {
    return (
      kind: selectMode == SelectMode.lasso ? CanvasCursorKind.selectLasso : CanvasCursorKind.selectRectangle,
      cursor: CanvasImageCursor.select(selectMode, scale: scale),
    );
  }
  if (brush) return (kind: CanvasCursorKind.brush, cursor: CanvasImageCursor.brush(diameter: brushDiameter, scale: scale));
  return (kind: null, cursor: MouseCursor.defer);
}
