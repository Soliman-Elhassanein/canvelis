import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/values.dart';
import '../screens/brush_cursor.dart' show eraserCursorDiameterPx;
import '../theme/brand.dart' show BrandTokens;
import 'pdf_mark_painter.dart';
import 'pdf_pages_view.dart';
import 'pdf_reading.dart';

class PdfColumnInk {
  PdfColumnInk(this.id, this.reading, this.pen);

  final int id;
  final PdfReading reading;
  final PdfPen? pen;
  final samples = <PointerSample>[];
  final removed = <int>{};
  final erased = <String, RemovePdfMark>{};
  final _runs = <({String id, PdfSpot spot, List<PdfPoint> points})>[];
  List<AddPdfMark>? _marks;
  Offset? _last;
  bool get erasing => pen == null;

  List<AddPdfMark> get marks => _marks ??= [
    for (final (:id, :spot, :points) in _runs)
      AddPdfMark(reading.scroll!.layout.pages[spot.index], PdfInkMark(
        id: id,
        color: pen!.color,
        width: pen!.width / spot.width,
        highlighter: pen!.highlighter,
        strokes: [smoothPdfInk(points, tolerance: .2 / spot.width, shape: spot.height / spot.width)],
      )),
  ];

  bool add(PointerSample sample) {
    final view = reading.columnView;
    if (view == null) return false;
    final at = Offset(sample.x, sample.y) - view.topLeft;
    final from = _last ?? at;
    if (_last == at) {
      if (!erasing) samples.add(sample);
      return true;
    }
    _last = at;
    if (erasing) {
      const radius = eraserCursorDiameterPx / 2;
      final steps = math.max(1, ((at - from).distance / radius).ceil());
      for (var i = 1; i <= steps; i++) {
        reading.marking.collectErase(Offset.lerp(from, at, i / steps)!, radius, removed, erased);
      }
      return true;
    }
    final scroll = reading.scroll!;
    final first = scroll.spot(0);
    final last = scroll.spot(scroll.layout.pages.length - 1);
    if (at.dx < first.left - 8 || at.dx > first.left + first.width + 8 ||
        at.dy < first.top || at.dy > last.top + last.height) {
      return false;
    }
    samples.add(sample);
    _marks = null;
    final visible = scroll.visible;
    for (final spot in at.dy < from.dy ? visible.reversed : visible) {
      if (math.max(at.dy, from.dy) < spot.top || math.min(at.dy, from.dy) > spot.top + spot.height) continue;
      if (_runs.isEmpty || _runs.last.spot.index != spot.index || from.dy < spot.top || from.dy > spot.top + spot.height) {
        _runs.add((id: PdfMark.newId(), spot: spot, points: []));
      }
      _append(spot, from, at);
      _append(spot, at, from);
    }
    return true;
  }

  void _append(PdfSpot spot, Offset at, Offset other) {
    final y = at.dy.clamp(spot.top, spot.top + spot.height);
    final x = y == at.dy ? at.dx : at.dx + (other.dx - at.dx) * (y - at.dy) / (other.dy - at.dy);
    final point = (x: ((x - spot.left) / spot.width).clamp(0.0, 1.0), y: ((y - spot.top) / spot.height).clamp(0.0, 1.0));
    final points = _runs.last.points;
    if (points.lastOrNull != point) points.add(point);
  }

  Widget overlay(RRect card, List<RRect> above) {
    final view = reading.columnView!;
    final area = view.inflate(6);
    return Positioned.fromRect(rect: area, child: IgnorePointer(child: RepaintBoundary(child: Builder(builder: (context) => CustomPaint(
      key: const ValueKey('pdf-ink-ring'),
      painter: _LiveInk(this, area, view, card, above, BrandTokens.of(context).selection),
    )))));
  }
}

class _LiveInk extends CustomPainter {
  _LiveInk(this.ink, this.area, this.view, this.card, this.above, this.selection);

  final Color selection;

  final PdfColumnInk ink;
  final Rect area;
  final Rect view;
  final RRect card;
  final List<RRect> above;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.translate(-area.left, -area.top);
    for (final other in above) {
      canvas.clipPath(Path()..fillType = PathFillType.evenOdd..addRect(area)..addRRect(other));
    }
    canvas.drawRRect(card.inflate(3.5), Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..color = Colors.white);
    canvas.drawRRect(card.inflate(3.5), Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..color = selection);
    canvas.clipRRect(card);
    canvas.clipRect(view);
    canvas.translate(view.left, view.top);
    final reading = ink.reading;
    for (final change in ink.marks) {
      final spot = reading.spotOf(reading.scroll!.layout.indexOf(change.page)!);
      if (spot == null) continue;
      final sheet = pdfPageRect(spot, reading.pixelRatio);
      canvas.save();
      canvas.clipRect(sheet);
      paintPdfMark(canvas, change.mark, sheet, reading.pdf.contents!.sizes[change.page]);
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_LiveInk oldDelegate) => true;
}
