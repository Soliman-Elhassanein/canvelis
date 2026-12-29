import 'package:flutter/material.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/render/vello_compose.dart' show VelloCanvas;
import 'pdf_reading.dart';

void paintPdfHighlight(Canvas canvas, Rect rect, Color color) {
  if (canvas is VelloCanvas) {
    canvas
      ..saveLayer(null, Paint()..blendMode = BlendMode.multiply)
      ..drawRect(rect, Paint()..color = color)
      ..restore();
  } else {
    canvas.drawRect(rect, Paint()
      ..color = color
      ..blendMode = BlendMode.multiply);
  }
}

List<Offset> pdfNotePolygon(PdfPoint at, Rect page, PdfPageSize size) {
  final corner = Offset(page.left + at.x * page.width, page.top + at.y * page.height);
  final side = pdfNoteSide * (page.width / size.width);
  return [for (final (x, y) in pdfNoteShape) corner + Offset(x, y) * side];
}

Path pdfNoteBody(List<Offset> shape) => Path()..addPolygon(shape.take(pdfNoteSheetPoints).toList(), true);

void paintPdfMark(Canvas canvas, PdfMark mark, Rect page, PdfPageSize size) {
  final color = Color(mark.color);
  final point = page.width / size.width;
  Offset at(PdfPoint p) => Offset(page.left + p.x * page.width, page.top + p.y * page.height);
  switch (mark) {
    case PdfTextMark(:final lines, :final kind):
      for (final line in lines) {
        final rect = pdfPartRect(line, page);
        if (kind == PdfTextMarkKind.highlight) {
          paintPdfHighlight(canvas, rect, color);
        } else {
          final y = kind == PdfTextMarkKind.underline ? rect.bottom - point : rect.center.dy;
          canvas.drawLine(Offset(rect.left, y), Offset(rect.right, y), Paint()
            ..color = color
            ..strokeWidth = point);
        }
      }
    case PdfInkMark(:final strokes, :final width, :final highlighter):
      if (canvas is VelloCanvas) {
        if (highlighter) canvas.saveLayer(null, Paint()..blendMode = BlendMode.multiply);
        canvas.roundStroke(strokes.map((stroke) => stroke.map(at).toList()), width * page.width, color);
        if (highlighter) canvas.restore();
        return;
      }
      final path = Path();
      for (final stroke in strokes) {
        final start = at(stroke.first);
        path.moveTo(start.dx, start.dy);
        for (final next in stroke.length == 1 ? stroke : stroke.skip(1)) {
          path.lineTo(at(next).dx, at(next).dy);
        }
      }
      canvas.drawPath(path, Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width * page.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..blendMode = highlighter ? BlendMode.multiply : BlendMode.srcOver);
    case PdfNoteMark():
      final shape = pdfNotePolygon(mark.at, page, size);
      if (canvas is VelloCanvas) {
        canvas
          ..fillPolygon(shape.take(pdfNoteSheetPoints), color)
          ..fillPolygon(shape.skip(pdfNoteSheetPoints), Colors.white);
        return;
      }
      canvas
        ..drawPath(pdfNoteBody(shape), Paint()..color = color)
        ..drawPath(Path()..addPolygon(shape.skip(pdfNoteSheetPoints).toList(), true),
            Paint()..color = color.withValues(alpha: 1, red: 1, green: 1, blue: 1));
  }
}
