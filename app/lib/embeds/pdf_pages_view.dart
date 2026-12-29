import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_text.dart';
import '../canvas/render/vello_compose.dart' show VelloCanvas;
import '../screens/hold_to_straighten.dart';
import '../theme/app_scale.dart';
import '../theme/brand.dart';
import 'pdf_comments.dart';
import 'pdf_mark_painter.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';

enum PdfPress { ignore, scroll, hand, select, draw, holdToErase, erase }

bool pdfPenButton(PointerDownEvent event) =>
    (event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus) &&
    event.buttons != kStylusContact;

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
    _reading.stopPicking();
    _fling.dispose();
    super.dispose();
  }

  void _flung() {
    final step = _fling.value - _flungBy;
    _flungBy = _fling.value;
    _reading.scrollBy(-_direction.dx * step, -_direction.dy * step);
  }

  void _down(PointerDownEvent event) {
    if (pdfPenButton(event) || _selectPen != null) return;
    if (_reading.marking.notePointer != null) {
      if (!_penNote) _reading.marking.endNote(cancel: true);
      return;
    }
    if (_held.length >= 2 || _marking != null) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons & (kPrimaryButton | kMiddleMouseButton) == 0) return;
    final press = widget.press(event);
    if (press == PdfPress.ignore) return;
    if (_picking != null) {
      if (event.kind != PointerDeviceKind.touch || !_held.containsKey(_picking)) return;
      _picking = null;
      _reading.cancelPicking();
    }
    if (_checking case final first?) {
      if (first.kind != PointerDeviceKind.touch && _pendingEnd == null) return;
      _checking = null;
      if (_pendingEnd == null) _startScroll(first);
    }
    final marks = press == PdfPress.draw || press == PdfPress.holdToErase || press == PdfPress.erase;
    _fling.stop();
    _reading.focus.requestFocus();
    _tap = _held.isEmpty && (event.kind != PointerDeviceKind.mouse || event.buttons & kMiddleMouseButton == 0);
    _canDoubleTap = press == PdfPress.select || event.kind == PointerDeviceKind.touch;
    _pressed = event.localPosition;
    _hold?.cancel();
    _reading.marking.dismiss();
    if (_hand != null || press == PdfPress.hand) {
      if (_hand == null) setState(() => _hand = event.kind);
      _reading.picker.clear();
      return _startScroll(event, pickWord: false);
    }
    if (_tap && _reading.pressNote(_pressed, event.pointer)) {
      _penNote = event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus;
      return;
    }
    if (press == PdfPress.select && _held.isEmpty) {
      if (event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus) _selectPen = event.pointer;
      final place = _reading.placeOn(_pressed);
      if (event.kind != PointerDeviceKind.mouse) {
        if (place == null) return _startScroll(event, pickWord: false);
        unawaited(_selectOrScroll(event, _reading.picker.hasTextAt(place)));
        return;
      }
      _picking = event.pointer;
      return;
    }
    if (marks) {
      _held.clear();
      _speed = null;
      _marking = event.pointer;
      _leftSheet = false;
      _erasing = press == PdfPress.erase;
      _pointer = event.localPosition;
      if (_erasing) {
        _erase(event.localPosition);
      } else if (!_reading.marking.startStroke(event.localPosition, widget.pen())) {
        _marking = null;
      } else if (press == PdfPress.holdToErase) {
        _hold = Timer(_holdTime, () {
          _reading.marking.dropStroke();
          _erasing = true;
          _erase(_pointer);
        });
      }
      return;
    }
    _startScroll(event);
  }

  PointerDownEvent? _checking;
  PointerMoveEvent? _pendingMove;
  PointerEvent? _pendingEnd;

  Future<void> _selectOrScroll(PointerDownEvent event, Future<bool> hit) async {
    _checking = event;
    _pendingMove = null;
    _pendingEnd = null;
    final text = await hit;
    if (!mounted || _checking != event) return;
    _checking = null;
    if (text) {
      _picking = event.pointer;
      if (event.kind == PointerDeviceKind.touch) {
        _held[event.pointer] = event.localPosition;
        _hold = Timer(_holdTime, () => _reading.pick(_pressed, words: true));
      }
    } else {
      _startScroll(event, pickWord: false);
    }
    if (_pendingMove case final move?) _move(move);
    if (_pendingEnd case final end?) _up(end);
  }

  void _startScroll(PointerDownEvent event, {bool pickWord = true}) {
    _held[event.pointer] = event.localPosition;
    if (pickWord && event.kind == PointerDeviceKind.touch && _held.length == 1) _hold = Timer(_holdTime, () => _pickWord(event.pointer));
    _speed = _held.length == 1 ? (VelocityTracker.withKind(event.kind)..addPosition(event.timeStamp, event.localPosition)) : null;
  }

  static const _mostPixels = 4096.0;
  static const _holdTime = Duration(milliseconds: 500);
  static const _slop = 8.0;

  Timer? _hold;
  int? _selectPen;
  int? _picking;
  int? _marking;
  bool _erasing = false;
  bool _leftSheet = false;
  PointerDeviceKind? _hand;
  bool _tap = false;
  bool _canDoubleTap = false;
  bool _penNote = false;
  Offset _pressed = Offset.zero;
  Offset _pointer = Offset.zero;

  void _pickWord(int pointer) {
    if (_held.length != 1 || !_held.containsKey(pointer)) return;
    _speed = null;
    _picking = pointer;
    _reading.pick(_pressed, words: true);
  }

  void _pickEnd(PointerEvent event) {
    _held.remove(event.pointer);
    _picking = null;
    if (event is PointerCancelEvent) return _reading.cancelPicking();
    _reading.stopPicking();
    if (_reading.picker.picking) return _reading.picker.finish();
    if (event is PointerUpEvent) _click(event);
  }

  void _click(PointerUpEvent event) {
    if (_tap) _reading.click(event.localPosition, event.timeStamp, twice: _canDoubleTap, links: true);
  }

  bool _outsideSheet(PointerEvent event) => _reading.sheetClip?.call()?.contains(event.localPosition) == false;

  bool _hiddenNoteDestination() {
    final at = _reading.marking.noteDestination;
    if (at == null) return false;
    final sheet = _reading.sheetClip?.call();
    if (sheet == null) return false;
    final spot = _reading.spotOf(at.index);
    if (spot == null || sheet.isEmpty) return true;
    final view = context.findRenderObject()! as RenderBox;
    final ratio = View.of(context).devicePixelRatio;
    Offset snap(Offset local) {
      final pixel = view.localToGlobal(local) * ratio;
      return view.globalToLocal(Offset(pixel.dx.round() / ratio, pixel.dy.round() / ratio));
    }
    final hardClip = Rect.fromPoints(snap(sheet.topLeft), snap(sheet.bottomRight));
    final page = pdfPageRect(spot, _reading.pixelRatio);
    final clip = hardClip.intersect(Offset.zero & view.size).intersect(page);
    if (clip.isEmpty) return true;
    final size = _reading.pdf.contents!.sizes[_reading.scroll!.layout.pages[at.index]];
    final glyph = pdfNoteBody(pdfNotePolygon((x: at.x, y: at.y), page, size));
    return Path.combine(PathOperation.intersect, glyph, Path()..addRect(clip)).getBounds().isEmpty;
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer == _reading.marking.notePointer) {
      if (_outsideSheet(event)) return _reading.marking.endNote(cancel: true);
      if (_reading.marking.dragging || (event.localPosition - _pressed).distance > _slop) {
        _reading.marking.dragNote(event.localPosition);
      }
      return;
    }
    _trackTap(event);
    if (event.pointer == _checking?.pointer) {
      _pendingMove = event;
      return;
    }
    if (event.pointer == _picking) {
      if (event.kind == PointerDeviceKind.touch) _held[event.pointer] = event.localPosition;
      if ((event.localPosition - _pressed).distance >= 3) _hold?.cancel();
      return _reading.dragPick(_pressed, event.localPosition);
    }
    if (event.pointer == _marking) {
      if (_erasing) {
        _erase(event.localPosition);
      } else {
        if (_leftSheet) return;
        if (_outsideSheet(event)) {
          _hold?.cancel();
          _leftSheet = true;
          return;
        }
        if ((event.localPosition - _pressed).distance > HoldToStraighten.slopPx) _hold?.cancel();
        _reading.marking.moveStroke(event.localPosition);
      }
      return;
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
    _reading.marking.erase(_pointer, to);
    _pointer = to;
  }

  void _markEnd(PointerEvent event) {
    _marking = null;
    if (_erasing) {
      _reading.marking.endErasing(cancel: event is PointerCancelEvent);
    } else if (event is PointerCancelEvent) {
      _reading.marking.dropStroke();
    } else {
      _reading.marking.endStroke();
    }
  }

  void _trackTap(PointerEvent event) {
    if (!_tap || event.pointer != _checking?.pointer && event.pointer != _picking && !_held.containsKey(event.pointer)) return;
    if ((event.localPosition - _pressed).distance <= _slop) return;
    _tap = false;
    _hold?.cancel();
    _reading.breakDoubleTap();
  }

  void _up(PointerEvent event) {
    if (_hand != null && !mounted) return;
    if (_selectPen == event.pointer) _selectPen = null;
    _trackTap(event);
    if (event.pointer == _checking?.pointer) {
      if (_tap || _pendingMove == null || event is PointerCancelEvent) {
        _checking = null;
        if (event is PointerCancelEvent) return _reading.cancelPicking();
        if (event is PointerUpEvent) _click(event);
        return;
      }
      _pendingEnd = event;
      return;
    }
    if (event.pointer == _picking || event.pointer == _marking) _hold?.cancel();
    if (event.pointer == _reading.marking.notePointer) {
      return _reading.marking.endNote(
        cancel: event is PointerCancelEvent || _outsideSheet(event) || _hiddenNoteDestination(),
      );
    }
    if (event.pointer == _marking) return _markEnd(event);
    if (event.pointer == _picking) return _pickEnd(event);
    if (!_held.containsKey(event.pointer)) return;
    _hold?.cancel();
    if (event is PointerCancelEvent && _canDoubleTap) _reading.cancelPicking();
    if (event is PointerUpEvent && _held.length == 1 && _tap) {
      if (_hand != null) {
        _reading.followLink(event.localPosition);
      } else {
        _click(event);
      }
    }
    _held.remove(event.pointer);
    if (_held.isEmpty && _hand != null) setState(() => _hand = null);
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
      _reading.wheel(event);
    });
  }

  double _pinched = 1;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final most = _mostPixels / constraints.biggest.longestSide;
    _reading.show(constraints.biggest, math.min(ratio, most), enlarged: ratio > most);
    final zoom = ratio / (View.of(context).devicePixelRatio * AppScale.of(context));
    return Stack(fit: StackFit.expand, children: [
      _page(),
      ListenableBuilder(
        listenable: _reading,
        builder: (_, _) => PdfCommentPins(
          comments: commentsOn(_reading),
          zoom: zoom,
          open: (entry) => _reading.marking.openComment(entry.spot.index, entry.mark, inCanvas: entry.inCanvas),
        ),
      ),
    ]);
  });

  Widget _page() => Listener(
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
        cursor: _hand == PointerDeviceKind.mouse ? SystemMouseCursors.grabbing : widget.cursor,
        child: ListenableBuilder(
          listenable: _reading,
          child: RepaintBoundary(child: CustomPaint(size: Size.infinite, painter: PdfPagesPainter(_reading))),
          builder: (_, child) => Stack(fit: StackFit.expand, children: [
            child!,
            if (_hand == null && widget.cursor != SystemMouseCursors.precise)
              for (final hit in _reading.visibleLinks)
                Positioned.fromRect(rect: hit.rect, child: const MouseRegion(cursor: SystemMouseCursors.click)),
          ]),
        ),
      ),
    );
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
      final rect = pdfPageRect(spot, reading.pixelRatio);
      canvas
        ..save()
        ..clipRect(rect);
      _paintPage(canvas, page, scroll, spot, rasters);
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
    void overlay(ui.Image? image) {
      for (final mark in reading.pdf.missingFrom(page, rasters.versionOf(image))) {
        paintPdfMark(canvas, mark, rect, reading.pdf.contents!.sizes[page]);
      }
    }

    if (whole != null) _drawImage(canvas, whole, rect, whole.width == width);
    if (reading.pdf.undrawn.isNotEmpty) overlay(whole);
    if (whole == null) return;
    for (final key in tilesOf(scroll, spot, rasters, ratio)) {
      final tile = rasters.tile(key);
      if (tile == null) continue;
      final bounds = Rect.fromLTWH(rect.left + key.column * pdfTileSide / ratio,
          rect.top + key.row * pdfTileSide / ratio, tile.width / ratio, tile.height / ratio);
      _drawImage(canvas, tile, bounds, true);
      if (reading.pdf.undrawn.isNotEmpty) {
        canvas.save();
        canvas.clipRect(bounds);
        overlay(tile);
        canvas.restore();
      }
    }
  }

  void _paintHits(Canvas canvas, int page, Rect rect) {
    final finder = reading.finder;
    if (finder == null) return;
    for (final (index, match) in finder.matches.indexed) {
      if (match.page != page) continue;
      final color = index == finder.current ? pdfCurrentHitColor : pdfHitColor;
      for (final line in match.lines) {
        final bounds = pdfPartRect(line, rect);
        paintPdfHighlight(canvas, bounds, color);
        if (index == finder.current) {
          canvas.drawRect(bounds.inflate(1), Paint()
            ..color = darkTextColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2);
        }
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
        BoxShadow(offset: const Offset(0, 1), color: Colors.black.withValues(alpha: 0.2), blurRadius: 1.73));
  } else {
    canvas.drawRect(rect.shift(const Offset(0, 1)), Paint()
      ..color = Colors.black.withValues(alpha: 0.2)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5));
  }
  canvas.drawRect(rect, Paint()..color = Colors.white);
}
