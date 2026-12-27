import 'dart:typed_data';

import '../../src/rust/api.dart' show PdfMarkData, PdfMarkKind;
import '../app/pdf_marks.dart';

PdfMarkData pdfMarkData(AddPdfMark change) {
  final (kind, places, width, text) = switch (change.mark) {
    PdfTextMark(:final kind, :final lines, :final words, :final comment) => (
        switch (kind) {
          PdfTextMarkKind.highlight => PdfMarkKind.highlight,
          PdfTextMarkKind.underline => PdfMarkKind.underline,
          PdfTextMarkKind.strikeOut => PdfMarkKind.strikeOut,
        },
        [for (final line in lines) ...[line.left, line.top, line.right, line.bottom]],
        0.0,
        comment.isEmpty ? words : '$words\u0000$comment',
      ),
    PdfInkMark(:final highlighter, :final strokes, :final width) => (
        highlighter ? PdfMarkKind.highlighter : PdfMarkKind.pen,
        [for (final point in strokes.single) ...[point.x, point.y]],
        width,
        '',
      ),
    PdfNoteMark(:final at, :final text) => (PdfMarkKind.note, [at.x, at.y], 0.0, text),
  };
  return PdfMarkData(page: change.page, color: change.mark.color, kind: kind, places: Float32List.fromList(places),
      width: width, text: text);
}

AddPdfMark pdfMarkOf(int index, PdfMarkData data) {
  final id = '$index';
  final color = data.color;
  final at = data.places;
  PdfTextMark text(PdfTextMarkKind kind) {
    final split = data.text.indexOf('\u0000');
    return PdfTextMark(id: id, color: color, kind: kind,
      words: split < 0 ? data.text : data.text.substring(0, split),
      comment: split < 0 ? '' : data.text.substring(split + 1),
      lines: [
        for (var i = 0; i < at.length; i += 4) (left: at[i], top: at[i + 1], right: at[i + 2], bottom: at[i + 3]),
      ],
    );
  }
  PdfInkMark ink({required bool highlighter}) => PdfInkMark(id: id, color: color, width: data.width, highlighter: highlighter,
      strokes: [[for (var i = 0; i < at.length; i += 2) (x: at[i], y: at[i + 1])]]);
  return AddPdfMark(data.page, switch (data.kind) {
    PdfMarkKind.highlight => text(PdfTextMarkKind.highlight),
    PdfMarkKind.underline => text(PdfTextMarkKind.underline),
    PdfMarkKind.strikeOut => text(PdfTextMarkKind.strikeOut),
    PdfMarkKind.pen => ink(highlighter: false),
    PdfMarkKind.highlighter => ink(highlighter: true),
    PdfMarkKind.note => PdfNoteMark(id: id, color: color, at: (x: at[0], y: at[1]), text: data.text),
  });
}
