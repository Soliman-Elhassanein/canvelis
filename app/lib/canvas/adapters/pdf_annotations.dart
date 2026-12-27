import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../app/pdf_appendix.dart';
import '../app/pdf_layout.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';
import 'pdf_engine.dart';

const _highlighterSubject = 'Highlighter';

String _textAt(pdf.FPDF_ANNOTATION mark, String key) => using((arena) {
  final name = key.toNativeUtf8(allocator: arena).cast<Char>();
  final size = pdfium.FPDFAnnot_GetStringValue(mark, name, nullptr, 0);
  if (size <= 2) return '';
  final value = arena<UnsignedShort>(size ~/ 2);
  pdfium.FPDFAnnot_GetStringValue(mark, name, value, size);
  return value.cast<Utf16>().toDartString(length: size ~/ 2 - 1);
});

void withoutPdfNotes(pdf.FPDF_PAGE page, void Function() draw) {
  final hidden = <pdf.FPDF_ANNOTATION, int>{};
  try {
    final count = pdfium.FPDFPage_GetAnnotCount(page);
    for (var i = 0; i < count; i++) {
      final mark = pdfium.FPDFPage_GetAnnot(page, i);
      if (mark == nullptr) continue;
      if (pdfium.FPDFAnnot_GetSubtype(mark) == pdf.FPDF_ANNOT_TEXT && PdfMark.owns(_textAt(mark, 'NM'))) {
        final flags = pdfium.FPDFAnnot_GetFlags(mark);
        hidden[mark] = flags;
        pdfium.FPDFAnnot_SetFlags(mark, flags | pdf.FPDF_ANNOT_FLAG_HIDDEN);
      } else {
        pdfium.FPDFPage_CloseAnnot(mark);
      }
    }
    draw();
  } finally {
    for (final MapEntry(key: mark, value: flags) in hidden.entries) {
      pdfium.FPDFAnnot_SetFlags(mark, flags);
      pdfium.FPDFPage_CloseAnnot(mark);
    }
  }
}

int? indexOfPdfMark(pdf.FPDF_PAGE page, String id) {
  for (var i = 0; i < pdfium.FPDFPage_GetAnnotCount(page); i++) {
    final mark = pdfium.FPDFPage_GetAnnot(page, i);
    if (mark == nullptr) continue;
    final found = _textAt(mark, 'NM') == id;
    pdfium.FPDFPage_CloseAnnot(mark);
    if (found) return i;
  }
  return null;
}

void applyPdfChange(pdf.FPDF_PAGE page, PdfChange change) {
  switch (change) {
    case AddPdfMark(:final mark):
      _add(page, mark);
    case RemovePdfMark(:final mark):
      final index = indexOfPdfMark(page, mark.id);
      if (index == null || pdfium.FPDFPage_RemoveAnnot(page, index) == 0) {
        throw PdfSaveFailed(PdfSaveProblem.markRefused, 'no mark ${mark.id}');
      }
  }
}

PdfPageSize _sizeOf(pdf.FPDF_PAGE page) =>
    (width: pdfium.FPDF_GetPageWidthF(page), height: pdfium.FPDF_GetPageHeightF(page));

void _add(pdf.FPDF_PAGE page, PdfMark mark) => using((arena) {
  final subtype = switch (mark) {
    PdfTextMark(kind: PdfTextMarkKind.highlight) => pdf.FPDF_ANNOT_HIGHLIGHT,
    PdfTextMark(kind: PdfTextMarkKind.underline) => pdf.FPDF_ANNOT_UNDERLINE,
    PdfTextMark(kind: PdfTextMarkKind.strikeOut) => pdf.FPDF_ANNOT_STRIKEOUT,
    PdfInkMark() => pdf.FPDF_ANNOT_INK,
    PdfNoteMark() => pdf.FPDF_ANNOT_TEXT,
  };
  final frame = PdfFrame.of(page);
  final size = _sizeOf(page);
  final annotation = pdfium.FPDFPage_CreateAnnot(page, subtype);
  if (annotation == nullptr) throw PdfSaveFailed(PdfSaveProblem.markRefused, mark.id);
  void need(int accepted) {
    if (accepted == 0) throw PdfSaveFailed(PdfSaveProblem.markRefused, mark.id);
  }

  void text(String key, String value) => need(pdfium.FPDFAnnot_SetStringValue(
    annotation,
    key.toNativeUtf8(allocator: arena).cast(),
    value.toNativeUtf16(allocator: arena).cast(),
  ));

  void bounds(double margin) {
    final part = mark.boundsOn(size);
    final a = frame.stored((x: part.left, y: part.top));
    final b = frame.stored((x: part.right, y: part.bottom));
    final rect = arena<pdf.FS_RECTF>();
    rect.ref
      ..left = math.min(a.x, b.x) - margin
      ..top = math.max(a.y, b.y) + margin
      ..right = math.max(a.x, b.x) + margin
      ..bottom = math.min(a.y, b.y) - margin;
    need(pdfium.FPDFAnnot_SetRect(annotation, rect));
  }

  void draw(String content) => need(pdfium.FPDFAnnot_SetAP(annotation, pdf.FPDF_ANNOT_APPEARANCEMODE_NORMAL,
      content.toNativeUtf16(allocator: arena).cast()));

  try {
    final color = mark.color;
    need(pdfium.FPDFAnnot_SetColor(annotation, pdf.FPDFANNOT_COLORTYPE.FPDFANNOT_COLORTYPE_Color,
        color >> 16 & 0xFF, color >> 8 & 0xFF, color & 0xFF, color >> 24 & 0xFF));
    need(pdfium.FPDFAnnot_SetFlags(annotation, pdf.FPDF_ANNOT_FLAG_PRINT));
    text('NM', mark.id);
    switch (mark) {
      case PdfTextMark(:final lines, :final kind, :final comment):
        if (comment.isNotEmpty) text('Contents', comment);
        for (final line in lines) {
          final [a, b, c, d] = [
            for (final (x, y) in [(line.left, line.top), (line.right, line.top), (line.left, line.bottom), (line.right, line.bottom)])
              frame.stored((x: x, y: y)),
          ];
          final quad = arena<pdf.FS_QUADPOINTSF>();
          quad.ref
            ..x1 = a.x
            ..y1 = a.y
            ..x2 = b.x
            ..y2 = b.y
            ..x3 = c.x
            ..y3 = c.y
            ..x4 = d.x
            ..y4 = d.y;
          need(pdfium.FPDFAnnot_AppendAttachmentPoints(annotation, quad));
        }
        bounds(0);
        if (kind != PdfTextMarkKind.highlight && !frame.upright) {
          draw(_strokes(color, 1, [
            for (final line in lines)
              if (kind == PdfTextMarkKind.underline ? line.bottom - 0.6 / size.height : (line.top + line.bottom) / 2 case final y)
                [frame.stored((x: line.left, y: y)), frame.stored((x: line.right, y: y))],
          ]));
        }
      case PdfInkMark():
        final width = mark.width * size.width;
        final strokes = [for (final stroke in mark.strokes) [for (final point in stroke) frame.stored(point)]];
        bounds(width);
        need(pdfium.FPDFAnnot_SetBorder(annotation, 0, 0, width));
        for (final stroke in strokes) {
          final points = arena<pdf.FS_POINTF>(stroke.length);
          for (final (i, point) in stroke.indexed) {
            (points + i).ref
              ..x = point.x
              ..y = point.y;
          }
          if (pdfium.FPDFAnnot_AddInkStroke(annotation, points, stroke.length) < 0) need(0);
        }
        if (mark.highlighter) {
          text('Subj', _highlighterSubject);
          need(pdfium.FPDFAnnot_AppendObject(annotation, _highlighterPath(color, width, strokes, arena)));
        } else {
          draw(_strokes(color, width, strokes));
        }
      case PdfNoteMark(:final at, text: final note):
        bounds(0);
        text('Contents', note);
        draw(_noteDrawing(color, [
          for (final (x, y) in pdfNoteShape)
            frame.stored((x: at.x + x * pdfNoteSide / size.width, y: at.y + y * pdfNoteSide / size.height)),
        ]));
    }
  } finally {
    pdfium.FPDFPage_CloseAnnot(annotation);
  }
});

String _n(double value) => value.toStringAsFixed(3);

String _rgb(int color) => [16, 8, 0].map((shift) => _n((color >> shift & 0xFF) / 255)).join(' ');

String _strokes(int color, double width, List<List<PdfPoint>> strokes) {
  final lines = [
    for (final stroke in strokes)
      [
        '${_n(stroke.first.x)} ${_n(stroke.first.y)} m',
        for (final p in stroke.length == 1 ? stroke : stroke.skip(1)) '${_n(p.x)} ${_n(p.y)} l',
      ].join(' '),
  ];
  return '${_rgb(color)} RG ${_n(width)} w 1 J 1 j ${lines.join(' ')} S';
}

String _noteDrawing(int color, List<PdfPoint> shape) {
  String path(Iterable<PdfPoint> points) =>
      '${[for (final (i, p) in points.indexed) '${_n(p.x)} ${_n(p.y)} ${i == 0 ? 'm' : 'l'}'].join(' ')} f';
  return '${_rgb(color)} rg ${path(shape.take(pdfNoteSheetPoints))} 1 1 1 rg ${path(shape.skip(pdfNoteSheetPoints))}';
}

pdf.FPDF_PAGEOBJECT _highlighterPath(int color, double width, List<List<PdfPoint>> strokes, Allocator arena) {
  final path = pdfium.FPDFPageObj_CreateNewPath(strokes.first.first.x, strokes.first.first.y);
  for (final (index, stroke) in strokes.indexed) {
    if (index > 0) pdfium.FPDFPath_MoveTo(path, stroke.first.x, stroke.first.y);
    for (final point in stroke.length == 1 ? stroke : stroke.skip(1)) {
      pdfium.FPDFPath_LineTo(path, point.x, point.y);
    }
  }
  pdfium
    ..FPDFPageObj_SetStrokeColor(path, color >> 16 & 0xFF, color >> 8 & 0xFF, color & 0xFF, color >> 24 & 0xFF)
    ..FPDFPageObj_SetStrokeWidth(path, width)
    ..FPDFPageObj_SetLineCap(path, pdf.FPDF_LINECAP_ROUND)
    ..FPDFPageObj_SetLineJoin(path, pdf.FPDF_LINEJOIN_ROUND)
    ..FPDFPath_SetDrawMode(path, pdf.FPDF_FILLMODE_NONE, 1)
    ..FPDFPageObj_SetBlendMode(path, 'Multiply'.toNativeUtf8(allocator: arena).cast());
  return path;
}

List<PdfMark> pdfMarksOn(pdf.FPDF_PAGE page, PdfPageText Function() readText,
    PdfReferences Function() snapshot, int pageIndex) {
  List<PdfOrigin> readOrigins() {
    for (var i = 0; i < pdfium.FPDFPage_GetAnnotCount(page); i++) {
      final annotation = pdfium.FPDFPage_GetAnnot(page, i);
      if (annotation != nullptr) pdfium.FPDFPage_CloseAnnot(annotation);
    }
    try {
      return snapshot().origins(pageIndex);
    } on PdfCannotAppend {
      return const [];
    }
  }

  late final origins = readOrigins();
  final marks = <PdfMark>[];
  final frame = PdfFrame.of(page);
  final size = _sizeOf(page);
  PdfPageText? text;
  for (var i = 0; i < pdfium.FPDFPage_GetAnnotCount(page); i++) {
    final annotation = pdfium.FPDFPage_GetAnnot(page, i);
    if (annotation == nullptr) continue;
    try {
      final mark = _markOf(annotation, frame, size, () => origins.elementAtOrNull(i));
      marks.addAll([
        if (mark is PdfTextMark)
          PdfTextMark(id: mark.id, origin: mark.origin, color: mark.color, kind: mark.kind, lines: mark.lines, comment: mark.comment,
              words: (text ??= readText()).textIn(mark.lines))
        else
          ?mark,
      ]);
    } finally {
      pdfium.FPDFPage_CloseAnnot(annotation);
    }
  }
  return marks;
}

PdfMark? _markOf(pdf.FPDF_ANNOTATION annotation, PdfFrame frame, PdfPageSize size, PdfOrigin? Function() source) => using((arena) {
  final kind = switch (pdfium.FPDFAnnot_GetSubtype(annotation)) {
    pdf.FPDF_ANNOT_HIGHLIGHT => PdfTextMarkKind.highlight,
    pdf.FPDF_ANNOT_UNDERLINE || pdf.FPDF_ANNOT_SQUIGGLY => PdfTextMarkKind.underline,
    pdf.FPDF_ANNOT_STRIKEOUT => PdfTextMarkKind.strikeOut,
    pdf.FPDF_ANNOT_INK || pdf.FPDF_ANNOT_TEXT => null,
    _ => (),
  };
  if (kind is! PdfTextMarkKind?) return null;
  final name = _textAt(annotation, 'NM');
  final origin = PdfMark.owns(name) ? null : source();
  final id = name.isEmpty && origin != null ? 'pdf-${origin.page}-${origin.group.first}' : name;
  final color = _colorOf(annotation, arena);
  if (kind != null) {
    final lines = [
      for (var i = 0; i < pdfium.FPDFAnnot_CountAttachmentPoints(annotation); i++) ?_quadAt(annotation, i, frame, arena),
    ];
    return lines.isEmpty ? null : PdfTextMark(id: id, origin: origin, color: color, kind: kind, lines: lines,
        comment: _textAt(annotation, 'Contents'));
  }
  if (pdfium.FPDFAnnot_GetSubtype(annotation) == pdf.FPDF_ANNOT_TEXT) {
    final rect = arena<pdf.FS_RECTF>();
    if (pdfium.FPDFAnnot_GetRect(annotation, rect) == 0) return null;
    final part = frame.partOf(rect.ref.left, rect.ref.top, rect.ref.right, rect.ref.bottom);
    return PdfNoteMark(id: id, origin: origin, color: color, at: (x: part.left, y: part.top), text: _textAt(annotation, 'Contents'));
  }
  final strokes = [
    for (var i = 0; i < pdfium.FPDFAnnot_GetInkListCount(annotation); i++)
      if (_inkAt(annotation, i, frame, arena) case final stroke when stroke.isNotEmpty) stroke,
  ];
  if (strokes.isEmpty) return null;
  final border = arena<Float>(3);
  final known = pdfium.FPDFAnnot_GetBorder(annotation, border, border + 1, border + 2) != 0;
  return PdfInkMark(
    id: id, origin: origin,
    color: color,
    width: (known ? border[2] : 1) / size.width,
    strokes: strokes,
    highlighter: _textAt(annotation, 'Subj') == _highlighterSubject,
  );
});

PdfPart? _quadAt(pdf.FPDF_ANNOTATION annotation, int index, PdfFrame frame, Allocator arena) {
  final quad = arena<pdf.FS_QUADPOINTSF>();
  if (pdfium.FPDFAnnot_GetAttachmentPoints(annotation, index, quad) == 0) return null;
  final q = quad.ref;
  final xs = [q.x1, q.x2, q.x3, q.x4];
  final ys = [q.y1, q.y2, q.y3, q.y4];
  return frame.partOf(xs.reduce(math.min), ys.reduce(math.max), xs.reduce(math.max), ys.reduce(math.min));
}

List<PdfPoint> _inkAt(pdf.FPDF_ANNOTATION annotation, int index, PdfFrame frame, Allocator arena) {
  final count = pdfium.FPDFAnnot_GetInkListPath(annotation, index, nullptr, 0);
  final points = arena<pdf.FS_POINTF>(math.max(1, count));
  pdfium.FPDFAnnot_GetInkListPath(annotation, index, points, count);
  return [for (var i = 0; i < count; i++) frame.shown((points + i).ref.x, (points + i).ref.y)];
}

final _lineColor = RegExp(r'([\d.]+) ([\d.]+) ([\d.]+) RG\b');
final _anyColor = RegExp(r'([\d.]+) ([\d.]+) ([\d.]+) (?:RG|rg)\b');

int _colorOf(pdf.FPDF_ANNOTATION annotation, Allocator arena) {
  final parts = arena<UnsignedInt>(4);
  if (pdfium.FPDFAnnot_GetColor(annotation, pdf.FPDFANNOT_COLORTYPE.FPDFANNOT_COLORTYPE_Color,
          parts, parts + 1, parts + 2, parts + 3) != 0) {
    return parts[3] << 24 | parts[0] << 16 | parts[1] << 8 | parts[2];
  }
  final size = pdfium.FPDFAnnot_GetAP(annotation, pdf.FPDF_ANNOT_APPEARANCEMODE_NORMAL, nullptr, 0);
  if (size <= 2) return 0xFF808080;
  final drawing = arena<UnsignedShort>(size ~/ 2);
  pdfium.FPDFAnnot_GetAP(annotation, pdf.FPDF_ANNOT_APPEARANCEMODE_NORMAL, drawing, size);
  final text = drawing.cast<Uint16>().asTypedList(math.min(size ~/ 2 - 1, 4096));
  final ink = pdfium.FPDFAnnot_GetSubtype(annotation) == pdf.FPDF_ANNOT_INK;
  final found = (ink ? _lineColor : _anyColor).firstMatch(String.fromCharCodes(Uint16List.fromList(text)));
  if (found == null) return 0xFF808080;
  int part(int group) => ((double.tryParse(found.group(group)!) ?? 0.5) * 255).round().clamp(0, 255);
  return 0xFF000000 | part(1) << 16 | part(2) << 8 | part(3);
}
