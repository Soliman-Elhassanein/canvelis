import 'dart:math' as math;
import 'dart:typed_data';

typedef PdfSpan = ({int first, int count});
typedef PdfPart = ({double left, double top, double right, double bottom});
typedef PdfLink = ({PdfPart bounds, int? page, Uri? address});
typedef PdfMatch = ({int page, int first, int count, List<PdfPart> lines});

const _hyphen = 0x02;

class PdfPageText {
  const PdfPageText(this.chars, this.boxes, {this.turned = false});

  final Uint32List chars;
  final Float32List boxes;
  final bool turned;

  int get length => chars.length;

  PdfPart box(int index) => (
    left: boxes[index * 4],
    top: boxes[index * 4 + 1],
    right: boxes[index * 4 + 2],
    bottom: boxes[index * 4 + 3],
  );

  bool _hasBox(int index) => boxes[index * 4 + 2] > boxes[index * 4] && boxes[index * 4 + 3] > boxes[index * 4 + 1];

  String textOf(PdfSpan span) =>
      String.fromCharCodes(chars, span.first, span.first + span.count)
          .replaceAll(RegExp('\u0002\\s*'), '')
          .replaceAll('\r\n', '\n')
          .replaceAll('\u0000', '');

  String textIn(List<PdfPart> parts) {
    final text = StringBuffer();
    for (var i = 0; i < length; i++) {
      if (!_hasBox(i)) continue;
      final (x, y) = ((boxes[i * 4] + boxes[i * 4 + 2]) / 2, (boxes[i * 4 + 1] + boxes[i * 4 + 3]) / 2);
      if (parts.every((part) => x < part.left || x > part.right || y < part.top || y > part.bottom)) continue;
      if (text.isNotEmpty && i > 0 && !_hasBox(i - 1) && chars[i - 1] != _hyphen) text.write(' ');
      if (chars[i] != _hyphen) text.writeCharCode(chars[i]);
    }
    return text.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  List<PdfPart> linesOf(PdfSpan span) {
    final lines = <PdfPart>[];
    for (var i = span.first; i < span.first + span.count; i++) {
      if (!_hasBox(i)) continue;
      final next = box(i);
      if (lines.isNotEmpty && _sameLine(lines.last, next)) {
        final line = lines.last;
        lines.last = (
          left: math.min(line.left, next.left),
          top: math.min(line.top, next.top),
          right: math.max(line.right, next.right),
          bottom: math.max(line.bottom, next.bottom),
        );
      } else {
        lines.add(next);
      }
    }
    return lines;
  }

  bool _sameLine(PdfPart a, PdfPart b) {
    final (a1, a2, b1, b2) = turned ? (a.left, a.right, b.left, b.right) : (a.top, a.bottom, b.top, b.bottom);
    final apart = turned
        ? math.max(a.top, b.top) - math.min(a.bottom, b.bottom)
        : math.max(a.left, b.left) - math.min(a.right, b.right);
    return math.min(a2, b2) - math.max(a1, b1) > 0.5 * math.min(a2 - a1, b2 - b1) && apart < 3 * (b2 - b1);
  }

  int? nearest(double x, double y, {double within = double.infinity}) {
    int? best;
    var least = within;
    for (var i = 0; i < length; i++) {
      if (!_hasBox(i)) continue;
      final dx = math.max(0.0, math.max(boxes[i * 4] - x, x - boxes[i * 4 + 2]));
      final dy = math.max(0.0, math.max(boxes[i * 4 + 1] - y, y - boxes[i * 4 + 3]));
      final distance = turned ? dx * 4 + dy : dx + dy * 4;
      if (distance < least || (distance == 0 && best == null)) {
        least = distance;
        best = i;
      }
    }
    return best;
  }

  bool holdsTextAt(double x, double y) {
    for (var i = 0; i < length; i++) {
      if (!_hasBox(i)) continue;
      final (:left, :top, :right, :bottom) = box(i);
      final (besides, above) = ((right - left) / 2, (bottom - top) / 2);
      if (x >= left - besides && x <= right + besides && y >= top - above && y <= bottom + above) return true;
    }
    return false;
  }

  static bool _isSpace(int char) =>
      char <= 0x20 && char != _hyphen || char == 0xA0 || char == 0x3000 || char >= 0x2000 && char <= 0x200B;

  static final _wordChar = RegExp(r"[\p{L}\p{N}\p{M}_'’]", unicode: true);

  bool _inWord(int index) => chars[index] == _hyphen || _wordChar.hasMatch(String.fromCharCode(chars[index]));

  PdfSpan wordAt(int index) {
    if (!_inWord(index)) return (first: index, count: 1);
    var first = index;
    var last = index;
    bool joins(int at) => _inWord(at) || (_isSpace(chars[at]) && _afterHyphen(at));
    while (first > 0 && joins(first - 1)) {
      first--;
    }
    while (last < length - 1 && joins(last + 1)) {
      last++;
    }
    return (first: first, count: last - first + 1);
  }

  bool _afterHyphen(int index) {
    var at = index;
    while (at >= 0 && _isSpace(chars[at])) {
      at--;
    }
    return at >= 0 && chars[at] == _hyphen;
  }

  static int _fold(int char) {
    if (char > 0xFFFF) return 0xFFFF;
    final small = String.fromCharCode(char).toLowerCase();
    return small.length == 1 ? small.codeUnitAt(0) : char;
  }

  String get folded => String.fromCharCodes([for (final char in chars) _fold(char)]);
}

RegExp? pdfQuery(String typed) {
  final words = typed.trim().split(RegExp(r'\s+')).where((word) => word.isNotEmpty);
  if (words.isEmpty) return null;
  return RegExp([
    for (final word in words)
      [for (final char in word.runes) RegExp.escape(String.fromCharCode(PdfPageText._fold(char)))]
          .join('(?:\u0002\\s*)?'),
  ].join(r'\s+'));
}
