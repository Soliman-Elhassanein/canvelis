import 'dart:math' as math;

import 'pdf_layout.dart';
import 'pdf_text.dart';

typedef PdfPoint = ({double x, double y});

const pdfNoteSide = 20.0;
const pdfNoteSheetPoints = 5;
const pdfNoteShape = [
  (0.08, 0.08), (0.92, 0.08), (0.92, 0.62), (0.62, 0.92), (0.08, 0.92),
  (0.62, 0.92), (0.62, 0.62), (0.92, 0.62),
];

enum PdfTextMarkKind { highlight, underline, strikeOut }

typedef PdfOrigin = ({int page, List<int> order, Set<int> group});

sealed class PdfMark {
  const PdfMark({required this.id, required this.color, this.origin});

  static const _ownStart = 'canvelis-';

  static String newId() {
    final random = math.Random.secure();
    return '$_ownStart${[for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join()}';
  }

  final PdfOrigin? origin;
  final String id;
  final int color;

  static bool owns(String id) => id.startsWith(_ownStart);

  String get key => origin == null ? id : 'pdf-${origin!.page}-${origin!.group.first}';

  bool get ours => owns(id);

  PdfPart boundsOn(PdfPageSize page);
}

class PdfTextMark extends PdfMark {
  const PdfTextMark({required super.id, super.origin, required super.color, required this.kind, required this.lines, this.words = '', this.comment = ''});

  final PdfTextMarkKind kind;
  final List<PdfPart> lines;
  final String words;
  final String comment;

  @override
  PdfPart boundsOn(PdfPageSize page) => _around([
    for (final line in lines) ...[(x: line.left, y: line.top), (x: line.right, y: line.bottom)],
  ]);
}

class PdfInkMark extends PdfMark {
  const PdfInkMark({required super.id, super.origin, required super.color, required this.width, required this.strokes, this.highlighter = false});

  final double width;
  final bool highlighter;
  final List<List<PdfPoint>> strokes;

  @override
  PdfPart boundsOn(PdfPageSize page) => _around(strokes.expand((stroke) => stroke));
}

class PdfNoteMark extends PdfMark {
  const PdfNoteMark({required super.id, super.origin, required super.color, required this.at, required this.text});

  final PdfPoint at;
  final String text;

  @override
  PdfPart boundsOn(PdfPageSize page) => (
    left: at.x,
    top: at.y,
    right: at.x + pdfNoteSide / page.width,
    bottom: at.y + pdfNoteSide / page.height,
  );
}

PdfPart _around(Iterable<PdfPoint> points) => (
  left: points.map((p) => p.x).fold(double.infinity, math.min),
  top: points.map((p) => p.y).fold(double.infinity, math.min),
  right: points.map((p) => p.x).fold(double.negativeInfinity, math.max),
  bottom: points.map((p) => p.y).fold(double.negativeInfinity, math.max),
);

sealed class PdfChange {
  const PdfChange(this.page, this.mark);

  final int page;
  final PdfMark mark;

  PdfChange get undone;
}

class AddPdfMark extends PdfChange {
  const AddPdfMark(super.page, super.mark);

  @override
  PdfChange get undone => RemovePdfMark(page, mark);
}

class RemovePdfMark extends PdfChange {
  const RemovePdfMark(super.page, super.mark);

  @override
  PdfChange get undone => AddPdfMark(page, mark);
}

List<PdfChange> undoneChanges(List<PdfChange> changes) => [for (final change in changes.reversed) change.undone];

List<PdfChange> netChanges(List<PdfChange> changes) {
  final kept = <PdfChange>[];
  for (final change in changes) {
    if (change is RemovePdfMark) {
      final added = kept.lastIndexWhere((other) => other.page == change.page && other.mark.key == change.mark.key);
      if (added >= 0 && kept[added] is AddPdfMark) {
        kept.removeAt(added);
        continue;
      }
    }
    kept.add(change);
  }
  return kept;
}

bool touchesPdfMark(PdfMark mark, PdfPageSize page, PdfPoint at, {required double within}) {
  final (px, py) = (at.x * page.width, at.y * page.height);
  switch (mark) {
    case PdfTextMark(:final lines):
      return lines.any((line) => _inside(line, page, px, py, within));
    case PdfNoteMark():
      return _inside(mark.boundsOn(page), page, px, py, within);
    case PdfInkMark(:final strokes, :final width):
      final reach = within + width * page.width / 2;
      for (final stroke in strokes) {
        for (var i = 0; i < stroke.length; i++) {
          final a = stroke[math.max(0, i - 1)];
          final b = stroke[i];
          if (_fromSegment(px, py, a.x * page.width, a.y * page.height, b.x * page.width, b.y * page.height) <= reach) {
            return true;
          }
        }
      }
      return false;
  }
}

bool _inside(PdfPart part, PdfPageSize page, double x, double y, double within) =>
    x >= part.left * page.width - within && x <= part.right * page.width + within &&
    y >= part.top * page.height - within && y <= part.bottom * page.height + within;

double _fromSegment(double x, double y, double ax, double ay, double bx, double by) {
  final (dx, dy) = (bx - ax, by - ay);
  final length = dx * dx + dy * dy;
  final t = length == 0 ? 0.0 : (((x - ax) * dx + (y - ay) * dy) / length).clamp(0.0, 1.0);
  final (ox, oy) = (x - ax - t * dx, y - ay - t * dy);
  return math.sqrt(ox * ox + oy * oy);
}

List<PdfPoint> smoothPdfInk(List<PdfPoint> raw, {required double tolerance, required double shape}) {
  if (raw.length < 3) return raw;
  var points = raw;
  for (var pass = 0; pass < 2; pass++) {
    points = [
      points.first,
      for (var i = 1; i < points.length - 1; i++)
        (
          x: (points[i - 1].x + 2 * points[i].x + points[i + 1].x) / 4,
          y: (points[i - 1].y + 2 * points[i].y + points[i + 1].y) / 4,
        ),
      points.last,
    ];
  }
  final keep = List.filled(points.length, false)
    ..[0] = true
    ..[points.length - 1] = true;
  final spans = [(0, points.length - 1)];
  while (spans.isNotEmpty) {
    final (first, last) = spans.removeLast();
    var worst = tolerance;
    int? at;
    for (var i = first + 1; i < last; i++) {
      final away = _fromSegment(points[i].x, points[i].y * shape, points[first].x, points[first].y * shape,
          points[last].x, points[last].y * shape);
      if (away > worst) (worst, at) = (away, i);
    }
    if (at == null) continue;
    keep[at] = true;
    spans.addAll([(first, at), (at, last)]);
  }
  return [for (var i = 0; i < points.length; i++) if (keep[i]) points[i]];
}
