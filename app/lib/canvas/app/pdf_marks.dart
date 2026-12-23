typedef PdfBox = ({double left, double top, double right, double bottom});
typedef PdfPoint = ({double x, double y});

enum PdfTextMarkKind { highlight, underline, strikeOut }

sealed class PdfMark {
  const PdfMark({required this.id, required this.color});

  final String id;
  final int color;
}

class PdfTextMark extends PdfMark {
  const PdfTextMark({required super.id, required super.color, required this.kind, required this.lines});

  final PdfTextMarkKind kind;
  final List<PdfBox> lines;
}

class PdfInkMark extends PdfMark {
  const PdfInkMark({required super.id, required super.color, required this.width, required this.strokes});

  final double width;
  final List<List<PdfPoint>> strokes;
}

class PdfNoteMark extends PdfMark {
  const PdfNoteMark({required super.id, required super.color, required this.at, required this.text});

  final PdfPoint at;
  final String text;
}

sealed class PdfChange {
  const PdfChange(this.page);

  final int page;
}

class AddPdfMark extends PdfChange {
  const AddPdfMark(super.page, this.mark);

  final PdfMark mark;
}

class RemovePdfMark extends PdfChange {
  const RemovePdfMark(super.page, this.id);

  final String id;
}
