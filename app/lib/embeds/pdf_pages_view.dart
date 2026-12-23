import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_text.dart';
import '../theme/brand.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';

class PdfPagesView extends StatefulWidget {
  const PdfPagesView({super.key, required this.reading, required this.accepts});

  final PdfReading reading;
  final bool Function(PointerDownEvent event) accepts;

  @override
  State<PdfPagesView> createState() => _PdfPagesViewState();
}

class _PdfPagesViewState extends State<PdfPagesView> with SingleTickerProviderStateMixin {
  late final AnimationController _fling;
  final _held = <int, Offset>{};
  VelocityTracker? _speed;
  Offset _direction = Offset.zero;
  double _flungBy = 0;

  PdfReading get _reading => widget.reading;

  @override
  void initState() {
    super.initState();
    _fling = AnimationController.unbounded(vsync: this)..addListener(_flung);
  }

  @override
  void dispose() {
    _fling.dispose();
    super.dispose();
  }

  void _flung() {
    final step = _fling.value - _flungBy;
    _flungBy = _fling.value;
    _reading.scrollBy(-_direction.dx * step, -_direction.dy * step);
  }

  void _down(PointerDownEvent event) {
    if (!widget.accepts(event) || _held.length >= 2) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons & (kPrimaryButton | kMiddleMouseButton) == 0) return;
    _fling.stop();
    Focus.maybeOf(context)?.requestFocus();
    _held[event.pointer] = event.localPosition;
    _speed = _held.length == 1 ? (VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.position)) : null;
  }

  void _move(PointerMoveEvent event) {
    final from = _held[event.pointer];
    if (from == null) return;
    final to = event.localPosition;
    _held[event.pointer] = to;
    final other = _held.entries.where((held) => held.key != event.pointer).firstOrNull?.value;
    if (other == null) {
      _speed?.addPosition(event.timeStamp, event.position);
      _reading.scrollBy(from.dx - to.dx, from.dy - to.dy);
      return;
    }
    final moved = (to - from) / 2;
    _reading.scrollBy(-moved.dx, -moved.dy);
    final before = (from - other).distance;
    final after = (to - other).distance;
    if (before > 0 && after > 0) _reading.zoomAt((to + other) / 2, after / before);
  }

  void _up(PointerEvent event) {
    if (_held.remove(event.pointer) == null) return;
    final speed = _speed?.getVelocity().pixelsPerSecond;
    _speed = null;
    if (_held.isNotEmpty || event is PointerCancelEvent || event.kind != PointerDeviceKind.touch) return;
    if (speed == null || speed.distance < kMinFlingVelocity) return;
    _direction = speed / speed.distance;
    _flungBy = 0;
    _fling.animateWith(FrictionSimulation(0.135, 0, math.min(speed.distance, kMaxFlingVelocity),
        tolerance: const Tolerance(velocity: 20, distance: 0.5)));
  }

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _fling.stop();
      final keys = HardwareKeyboard.instance;
      final by = event.scrollDelta;
      if (keys.isControlPressed || keys.isMetaPressed) {
        _reading.zoomAt(event.localPosition, math.exp(-by.dy / 200));
      } else if (keys.isShiftPressed && by.dx == 0) {
        _reading.scrollBy(by.dy, 0);
      } else {
        _reading.scrollBy(by.dx, by.dy);
      }
    });
  }

  double _pinched = 1;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) {
    _reading.show(constraints.biggest, MediaQuery.devicePixelRatioOf(context));
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _up,
      onPointerSignal: _signal,
      onPointerPanZoomStart: (_) {
        _fling.stop();
        _pinched = 1;
      },
      onPointerPanZoomUpdate: (event) {
        _reading.scrollBy(-event.localPanDelta.dx, -event.localPanDelta.dy);
        if (event.scale > 0 && event.scale != _pinched) {
          _reading.zoomAt(event.localPosition, event.scale / _pinched);
          _pinched = event.scale;
        }
      },
      child: RepaintBoundary(
        child: CustomPaint(size: Size.infinite, painter: PdfPagesPainter(_reading)),
      ),
    );
  });
}

class PdfPagesPainter extends CustomPainter {
  PdfPagesPainter(this.reading) : super(repaint: Listenable.merge([reading, reading.pdf.rasters]));

  final PdfReading reading;

  @override
  void paint(Canvas canvas, Size size) {
    final scroll = reading.scroll;
    final rasters = reading.pdf.rasters;
    if (scroll == null || rasters == null) return;
    canvas.clipRect(Offset.zero & size);
    for (final spot in scroll.visible) {
      final page = scroll.layout.pages[spot.index];
      paintPdfPaper(canvas, pdfPageRect(spot, reading.pixelRatio));
      _paintPage(canvas, page, scroll, spot, rasters);
      _paintHits(canvas, page, pdfPageRect(spot, reading.pixelRatio));
    }
  }

  void _paintPage(Canvas canvas, int page, PdfScroll scroll, PdfSpot spot, PdfRasters rasters) {
    final ratio = reading.pixelRatio;
    final rect = pdfPageRect(spot, ratio);
    final width = math.max(1, (spot.width * ratio).round());
    final whole = rasters.whole(page, width);
    if (whole == null) return;
    _drawImage(canvas, whole, rect, whole.width == width);
    for (final key in tilesOf(scroll, spot, rasters, ratio)) {
      final tile = rasters.tile(key);
      if (tile == null) continue;
      _drawImage(canvas, tile, Rect.fromLTWH(rect.left + key.column * pdfTileSide / ratio,
          rect.top + key.row * pdfTileSide / ratio, tile.width / ratio, tile.height / ratio), true);
    }
  }

  void _paintHits(Canvas canvas, int page, Rect rect) {
    final finder = reading.finder;
    if (finder == null) return;
    for (final (index, match) in finder.matches.indexed) {
      if (match.page != page) continue;
      final paint = Paint()
        ..color = index == finder.current ? pdfCurrentHitColor : pdfHitColor
        ..blendMode = BlendMode.multiply;
      for (final line in match.lines) {
        canvas.drawRect(pdfPartRect(line, rect), paint);
      }
    }
  }

  static void _drawImage(Canvas canvas, ui.Image image, Rect rect, bool exact) => canvas.drawImageRect(
    image,
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    rect,
    Paint()..filterQuality = exact ? FilterQuality.none : FilterQuality.medium,
  );

  @override
  bool shouldRepaint(PdfPagesPainter old) => old.reading != reading;
}

Rect pdfPageRect(PdfSpot spot, double ratio) {
  double snap(double value) => (value * ratio).round() / ratio;
  return Rect.fromLTWH(snap(spot.left), snap(spot.top), math.max(1, (spot.width * ratio).round()) / ratio, spot.height);
}

Rect pdfPartRect(PdfPart part, Rect page) => Rect.fromLTRB(
  page.left + part.left * page.width,
  page.top + part.top * page.height,
  page.left + part.right * page.width,
  page.top + part.bottom * page.height,
);

void paintPdfPaper(Canvas canvas, Rect rect) => canvas
  ..drawRect(rect.shift(const Offset(0, 1)), Paint()
    ..color = Colors.black.withValues(alpha: 0.2)
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5))
  ..drawRect(rect, Paint()..color = Colors.white);
