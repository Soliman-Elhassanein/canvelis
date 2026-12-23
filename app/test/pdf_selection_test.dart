import 'dart:typed_data';

import 'package:canvelis/canvas/app/pdf_selection.dart';
import 'package:canvelis/canvas/app/pdf_text.dart';
import 'package:flutter_test/flutter_test.dart';

PdfPageText _lines(List<String> lines) {
  final chars = <int>[];
  final boxes = <double>[];
  for (final (row, line) in lines.indexed) {
    for (final (column, char) in line.codeUnits.indexed) {
      chars.add(char);
      boxes.addAll([column * 0.05, 0.1 + row * 0.1, column * 0.05 + 0.05, 0.15 + row * 0.1]);
    }
    chars.addAll([13, 10]);
    boxes.addAll(List.filled(8, 0));
  }
  return PdfPageText(Uint32List.fromList(chars), Float32List.fromList(boxes));
}

PdfAt _at(int index, int column, int row) => (index: index, x: column * 0.05 + 0.02, y: 0.12 + row * 0.1);

void main() {
  final texts = {for (final index in [3, 4, 5]) index: _lines(['page $index one', 'last line'])};

  String read(PdfAt from, PdfAt to, {bool words = false}) => [
    for (final MapEntry(:key, :value) in pdfSelection(from, to, texts, words: words).entries) texts[key]!.textOf(value),
  ].join('|');

  test('a drag selects the same letters in both directions', () {
    expect(read(_at(3, 7, 0), _at(3, 3, 1)), 'one\nlast');
    expect(read(_at(3, 3, 1), _at(3, 7, 0)), 'one\nlast');
  });

  test('word by word grows to whole words at both ends', () {
    expect(read(_at(3, 1, 0), _at(3, 6, 1), words: true), 'page 3 one\nlast line');
    expect(read(_at(3, 8, 0), _at(3, 8, 0), words: true), 'one');
  });

  test('a drag over several pages takes the end of the first, the whole of the middle and the start of the last', () {
    const all = 'one\nlast line\n|page 4 one\nlast line\n|page';
    expect(read(_at(3, 7, 0), _at(5, 3, 0)), all);
    expect(read(_at(5, 3, 0), _at(3, 7, 0)), all);
  });

  test('a page without text gives nothing', () {
    expect(pdfSelection(_at(1, 1, 0), _at(1, 5, 0), {1: PdfPageText(Uint32List(0), Float32List(0))}, words: true), isEmpty);
  });
}
