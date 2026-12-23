import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:flutter_test/flutter_test.dart';

const _page = (width: 400.0, height: 800.0);

PdfInkMark _ink(String id, List<PdfPoint> stroke) => PdfInkMark(id: id, color: 0xFF000000, width: 0.01, strokes: [stroke]);

void main() {
  final a = _ink('a', [(x: 0.25, y: 0.25), (x: 0.75, y: 0.25)]);
  final b = _ink('b', [(x: 0.5, y: 0.5)]);

  test('an eraser reaches a line between its points, a dot and a note, and no further than its size', () {
    bool at(PdfMark mark, double x, double y) => touchesPdfMark(mark, _page, (x: x, y: y), within: 6);
    expect(at(a, 0.5, 0.25 + 7 / 800), isTrue);
    expect(at(a, 0.5, 0.25 + 9 / 800), isFalse);
    expect(at(b, 0.5 + 7 / 400, 0.5), isTrue);
    expect(at(b, 0.5 + 9 / 400, 0.5), isFalse);
    const note = PdfNoteMark(id: 'n', color: 0, at: (x: 0.5, y: 0.5), text: 'x');
    expect(at(note, 0.5 + 25 / 400, 0.5 + 25 / 800), isTrue);
    expect(at(note, 0.5 + 27 / 400, 0.5), isFalse);
  });

  test('undoing turns changes around in reverse order', () {
    final undone = undoneChanges([RemovePdfMark(1, a), AddPdfMark(1, b)]);
    expect([for (final change in undone) (change.runtimeType, change.mark.id)], [(RemovePdfMark, 'b'), (AddPdfMark, 'a')]);
  });

  test('a mark added and taken away before a save is never written', () {
    expect(netChanges([AddPdfMark(1, a), AddPdfMark(1, b), RemovePdfMark(1, a)]).map((c) => c.mark.id), ['b']);
    final again = netChanges([RemovePdfMark(1, a), AddPdfMark(1, a), RemovePdfMark(1, a)]);
    expect(again.map((c) => c.runtimeType), [RemovePdfMark]);
    expect(netChanges([AddPdfMark(1, a), RemovePdfMark(2, a)]), hasLength(2));
  });

  test('smoothing keeps the ends and corners of a stroke and drops points on a straight line', () {
    final line = [for (var i = 0; i <= 100; i++) (x: 0.2 + i * 0.005, y: 0.3)];
    expect(smoothPdfInk(line, tolerance: 0.0005, shape: 2), [line.first, line.last]);
    final corner = [
      for (var i = 0; i <= 50; i++) (x: 0.2 + i * 0.005, y: 0.3),
      for (var i = 1; i <= 50; i++) (x: 0.45, y: 0.3 + i * 0.005),
    ];
    final smooth = smoothPdfInk(corner, tolerance: 0.0005, shape: 2);
    expect(smooth.length, inInclusiveRange(4, 8));
    expect((smooth.first, smooth.last), (corner.first, corner.last));
    expect(smooth.any((p) => (p.x - 0.45).abs() < 0.005 && (p.y - 0.3).abs() < 0.005), isTrue);
    expect(smoothPdfInk([line.first], tolerance: 1, shape: 1), [line.first]);
  });
}
