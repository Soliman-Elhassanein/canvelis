import 'pdf_text.dart';

typedef PdfAt = ({int index, double x, double y});

(PdfAt, PdfAt) _inOrder(PdfAt from, PdfAt to) => from.index <= to.index ? (from, to) : (to, from);

Iterable<int> pdfPagesBetween(PdfAt from, PdfAt to) {
  final (start, end) = _inOrder(from, to);
  return Iterable.generate(end.index - start.index + 1, (i) => start.index + i);
}

Map<int, PdfSpan> pdfSelection(PdfAt from, PdfAt to, Map<int, PdfPageText> texts, {required bool words}) {
  final (start, end) = _inOrder(from, to);
  final spans = <int, PdfSpan>{};
  for (final index in pdfPagesBetween(from, to)) {
    final text = texts[index];
    if (text == null || text.length == 0) continue;
    final begin = index == start.index ? text.nearest(start.x, start.y) : 0;
    final finish = index == end.index ? text.nearest(end.x, end.y) : text.length - 1;
    if (begin == null || finish == null) continue;
    var (first, last) = begin <= finish ? (begin, finish) : (finish, begin);
    if (words) {
      first = text.wordAt(first).first;
      final word = text.wordAt(last);
      last = word.first + word.count - 1;
    }
    spans[index] = (first: first, count: last - first + 1);
  }
  return spans;
}
