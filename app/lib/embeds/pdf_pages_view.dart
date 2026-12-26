import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_text.dart';
import '../canvas/render/vello_compose.dart' show VelloCanvas;
import '../theme/brand.dart';
import '../screens/brush_cursor.dart' show eraserCursorDiameterPx;
import 'pdf_mark_painter.dart';
import 'pdf_marking.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';

enum PdfPress { ignore, scroll, select, draw, erase }

class PdfPagesView extends StatefulWidget {
  const PdfPagesView({super.key, required this.reading, required this.press, required this.cursor, required this.pen});

  final PdfReading reading;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor cursor;
  final PdfPen Function() pen;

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
    _hold?.cancel();
    _edge?.cancel();
    _fling.dispose();
    super.dispose();
  }

  void _flung() {
    final step = _fling.value - _flungBy;
    _flungBy = _fling.value;
    _reading.scrollBy(-_direction.dx * step, -_direction.dy * step);
  }

  void _down(PointerDownEvent event) {
    if (_reading.marking.notePointer != null) return _reading.marking.endNote(cancel: true);
    if (_held.length >= 2 || _picking != null || _marking != null) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons & (kPrimaryButton | kMiddleMouseButton) == 0) return;
    final press = widget.press(event);
    if (press == PdfPress.ignore) return;
    final marks = press == PdfPress.draw || press == PdfPress.erase;
    _fling.stop();
    _reading.focus.requestFocus();
    _mayFollowLink = _held.isEmpty && event.buttons & kMiddleMouseButton == 0;
    _pressed = event.localPosition;
    _hold?.cancel();
    _reading.marking.dismiss();
    if (_held.isEmpty && event.buttons & kMiddleMouseButton == 0 && _reading.marking.pressNote(_pressed, event.pointer)) {
      _lastClick = null;
      return;
    }
    if (press == PdfPress.select && _held.isEmpty) {
      _picking = event.pointer;
      return;
    }
    if (marks) {
      _held.clear();
      _speed = null;
      _marking = event.pointer;
      _erasing = press == PdfPress.erase;
      _pointer = event.localPosition;
      if (_erasing) {
        _erase(event.localPosition);
      } else if (!_reading.marking.startStroke(event.localPosition, widget.pen())) {
        _marking = null;
      }
      return;
    }
    _held[event.pointer] = event.localPosition;
    if (event.kind == PointerDeviceKind.touch && _held.length == 1) _hold = Timer(_holdTime, () => _pickWord(event.pointer));
    _speed = _held.length == 1 ? (VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.localPosition)) : null;
  }

  static const _mostPixels = 4096.0;
  static const _holdTime = Duration(milliseconds: 500);
  static const _slop = 8.0;
  static const _pickSlop = 3.0;
  static const _edgeZone = 24.0;

  Timer? _hold;
  Timer? _edge;
  int? _picking;
  int? _marking;
  bool _erasing = false;
  bool _mayFollowLink = false;
  Offset _pressed = Offset.zero;
  Offset _pointer = Offset.zero;
  ({Duration time, Offset at})? _lastClick;

  void _pickWord(int pointer) {
    if (_held.length != 1 || _held.remove(pointer) == null) return;
    _speed = null;
    _picking = pointer;
    _reading.pick(_pressed, words: true);
  }

  void _pickMove(Offset to) {
    if (!_reading.picker.picking) {
      if ((to - _pressed).distance < _pickSlop) return;
      _reading.pick(_pressed);
    }
    _pointer = to;
    _reading.pickTo(to);
    if (_pastEdge == 0) {
      _edge?.cancel();
      _edge = null;
    } else {
      _edge ??= Timer.periodic(const Duration(milliseconds: 16), (_) {
        _reading
          ..scrollBy(0, _pastEdge / 4)
          ..pickTo(_pointer);
      });
    }
  }

  double get _pastEdge {
    final height = context.size?.height ?? 0;
    if (_pointer.dy < _edgeZone) return _pointer.dy - _edgeZone;
    if (_pointer.dy > height - _edgeZone) return _pointer.dy - height + _edgeZone;
    return 0;
  }

  void _pickEnd(PointerEvent event) {
    _picking = null;
    _edge?.cancel();
    _edge = null;
    if (_reading.picker.picking) return _reading.picker.finish();
    if (event is PointerUpEvent) _click(event, twice: true);
  }

  void _click(PointerUpEvent event, {required bool twice}) {
    final last = _lastClick;
    _lastClick = (time: event.timeStamp, at: event.localPosition);
    if (twice && last != null && event.timeStamp - last.time < kDoubleTapTimeout &&
        (event.localPosition - last.at).distance < _slop) {
      unawaited(_reading.pickWordOrAddNote(event.localPosition));
    } else {
      _reading.picker.clear();
      _reading.marking.openMark(event.localPosition);
      if (_mayFollowLink && _reading.marking.edit == null) _reading.followLink(event.localPosition);
    }
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer == _reading.marking.notePointer) {
      if (_reading.marking.dragging || (event.localPosition - _pressed).distance > _slop) {
        _reading.marking.dragNote(event.localPosition);
      }
      return;
    }
    if (event.pointer == _picking) return _pickMove(event.localPosition);
    if (event.pointer == _marking) {
      if (_erasing) {
        _erase(event.localPosition);
      } else {
        _reading.marking.moveStroke(event.localPosition);
      }
      return;
    }
    if ((event.localPosition - _pressed).distance > _slop) {
      _mayFollowLink = false;
      _hold?.cancel();
    }
    final from = _held[event.pointer];
    if (from == null) return;
    final to = event.localPosition;
    _held[event.pointer] = to;
    final other = _held.entries.where((held) => held.key != event.pointer).firstOrNull?.value;
    if (other == null) {
      _speed?.addPosition(event.timeStamp, event.localPosition);
      _reading.scrollBy(from.dx - to.dx, from.dy - to.dy);
      return;
    }
    final moved = (to - from) / 2;
    _reading.scrollBy(-moved.dx, -moved.dy);
    final before = (from - other).distance;
    final after = (to - other).distance;
    if (before > 0 && after > 0) _reading.zoomAt((to + other) / 2, after / before);
  }

  void _erase(Offset to) {
    const radius = eraserCursorDiameterPx / 2;
    final steps = math.max(1, ((to - _pointer).distance / radius).ceil());
    for (var i = 1; i <= steps; i++) {
      _reading.marking.eraseAt(Offset.lerp(_pointer, to, i / steps)!, radius: radius);
    }
    _pointer = to;
  }

  void _markEnd(PointerEvent event) {
    _marking = null;
    if (_erasing) {
      _reading.marking.endErasing();
    } else if (event is PointerCancelEvent) {
      _reading.marking.dropStroke();
    } else {
      _reading.marking.endStroke();
    }
  }

  void _up(PointerEvent event) {
    if (event.pointer == _reading.marking.notePointer) return _reading.marking.endNote(cancel: event is PointerCancelEvent);
    if (event.pointer == _marking) return _markEnd(event);
    if (event.pointer == _picking) return _pickEnd(event);
    _hold?.cancel();
    if (event is PointerUpEvent && _held.length == 1 && _held.containsKey(event.pointer) &&
        (event.localPosition - _pressed).distance <= _slop) {
      _click(event, twice: event.kind == PointerDeviceKind.touch);
    }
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
      if (keys.isControlPressed || keys.isMetaPressed) {
        _reading.zoomAt(event.localPosition, math.exp(-event.scrollDelta.dy / 200));
      } else {
        _reading.wheel(event);
      }
    });
  }

  double _pinched = 1;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final most = _mostPixels / constraints.biggest.longestSide;
    _reading.show(constraints.biggest, math.min(ratio, most), enlarged: ratio > most);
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
      child: MouseRegion(
        cursor: widget.cursor,
        child: ListenableBuilder(
          listenable: _reading,
          child: RepaintBoundary(child: CustomPaint(size: Size.infinite, painter: PdfPagesPainter(_reading))),
          builder: (_, child) => Stack(fit: StackFit.expand, children: [
            child!,
            if (widget.cursor != SystemMouseCursors.precise)
              for (final hit in _reading.visibleLinks)
                Positioned.fromRect(rect: hit.rect, child: const MouseRegion(cursor: SystemMouseCursors.click)),
          ]),
        ),
      ),
    );
  });
}

class PdfPagesPainter extends CustomPainter {
  PdfPagesPainter(this.reading) : super(repaint: Listenable.merge([reading, reading.pdf, reading.pdf.rasters]));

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
      final rect = pdfPageRect(spot, reading.pixelRatio);
      canvas
        ..save()
        ..clipRect(rect);
      for (final mark in reading.marking.drawnOver(page)) {
        paintPdfMark(canvas, mark, rect, reading.pdf.contents!.sizes[page]);
      }
      canvas.restore();
      _paintHits(canvas, page, rect);
      for (final line in reading.picker.lines[spot.index] ?? const <PdfPart>[]) {
        canvas.drawRect(pdfPartRect(line, rect), Paint()..color = pdfSelectionColor);
      }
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

  void _drawImage(Canvas canvas, ui.Image image, Rect rect, bool exact) => canvas.drawImageRect(
    image,
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    rect,
    Paint()..filterQuality = exact && !reading.enlarged ? FilterQuality.none : FilterQuality.medium,
  );

  @override
  bool shouldRepaint(PdfPagesPainter old) => old.reading != reading;
}

Rect pdfPageRect(PdfSpot spot, double ratio) {
  double snap(double value) => (value * ratio).round() / ratio;
  return Rect.fromLTWH(snap(spot.left), snap(spot.top), math.max(1, (spot.width * ratio).round()) / ratio, spot.height);
}

void paintPdfPaper(Canvas canvas, Rect rect) {
  if (canvas is VelloCanvas) {
    canvas.drawCardShadow(RRect.fromRectAndRadius(rect, Radius.zero),
        const BoxShadow(offset: Offset(0, 1), color: Color(0x33000000), blurRadius: 1.73));
  } else {
    canvas.drawRect(rect.shift(const Offset(0, 1)), Paint()
      ..color = Colors.black.withValues(alpha: 0.2)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5));
  }
  canvas.drawRect(rect, Paint()..color = Colors.white);
}
