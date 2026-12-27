import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:canvelis/canvas/app/pdf_text.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdfium.dart';

const _book = 'test/fixtures/pdf/reading.pdf';

PdfPageText _typed(String text) {
  final chars = Uint32List.fromList(text.runes.toList());
  final boxes = Float32List(chars.length * 4);
  var x = 0.0;
  var y = 0.1;
  for (var i = 0; i < chars.length; i++) {
    if (chars[i] == 0x0A || chars[i] == 0x0D) {
      x = 0;
      if (chars[i] == 0x0A) y += 0.1;
      continue;
    }
    boxes.setAll(i * 4, [x, y, x + 0.02, y + 0.05]);
    x += 0.02;
  }
  return PdfPageText(chars, boxes);
}

void main() {
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await openPdf(_book);
  });
  tearDownAll(() => closePdf(_book));

  Future<List<PdfMatch>> search(String typed) => searchPdf(_book, typed, [for (var page = 0; page < 12; page++) page]);

  test('search ignores case, spacing and line ends, and keeps to the given pages', () async {
    expect(await search('LIKELY  to need'), hasLength(12));
    expect((await search('used longest ago')).first.lines, hasLength(2));
    expect((await search('number 333')).map((match) => match.page), [2]);
    expect(await search('   '), isEmpty);
    expect(await search(r'\d.*'), isEmpty);
    expect(await searchPdf(_book, 'cache', [4, 5]), hasLength(2));
  });

  test('a word split over two lines is found, picked and copied whole', () {
    final text = _typed('the replace\u0002\r\nment rule');
    final hit = pdfQuery('replacement')!.firstMatch(text.folded)!;
    expect((hit.start, hit.end), (4, 18));
    expect(text.wordAt(5), (first: 4, count: 14));
    expect(text.wordAt(16), (first: 4, count: 14));
    expect(text.textOf(text.wordAt(16)), 'replacement');
    expect(text.linesOf(text.wordAt(16)), hasLength(2));
  });

  test('text holds the space between its letters and lines, not the paper around it', () {
    final text = _typed('some words\nmore');
    final (:left, :top, :right, :bottom) = text.box(4);
    expect(text.holdsTextAt((left + right) / 2, (top + bottom) / 2), isTrue);
    final (last, below) = (text.box(9), text.box(11));
    expect(text.holdsTextAt(last.right + (last.right - last.left) * .4, last.top), isTrue);
    expect(text.holdsTextAt(last.right + (last.right - last.left) * .6, last.top), isFalse);
    expect(text.holdsTextAt(below.left, below.bottom + (below.bottom - below.top) * .6), isFalse);
    expect(_typed('').holdsTextAt(0, 0), isFalse);
  });

  test('the nearest letter is on the line under the pointer', () {
    final text = _typed('abcdef\nghi');
    expect(text.nearest(0.05, 0.12), 2);
    expect(text.nearest(0.9, 0.12), 5);
    expect(text.nearest(0.9, 0.22), 9);
    expect(text.nearest(0.9, 0.12, within: 0.1), isNull);
    expect(_typed('').nearest(0, 0), isNull);
  });

  test('letters sit where the page shows them, turned and cropped pages too', () async {
    for (final (page, width, height) in [(0, 440, 600), (4, 600, 440), (5, 420, 480)]) {
      final text = await readPdfText(_book, page);
      final line = text.linesOf((first: 0, count: 6)).single;
      final area = (page: page, pageWidth: width, pageHeight: height, left: 0, top: 0, width: width, height: height);
      final pixels = await renderPdf(_book, area);
      var left = width;
      var top = height;
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          if (pixels[(y * width + x) * 4] > 128) continue;
          if (page == 4 ? x > left : false) continue;
          if (y < top) top = y;
          if (x < left) left = x;
        }
      }
      if (page == 4) {
        expect(line.bottom - line.top, greaterThan(line.right - line.left));
        expect(line.top * height, closeTo(top, 3));
      } else {
        expect(line.left * width, closeTo(left, 3));
        expect(line.top * height, inInclusiveRange(top - 6, top + 1));
      }
    }
  });

  test('contents list only chapters with a chosen page and lead to it', () {
    const chapters = [
      PdfChapter(title: 'One', first: 0, last: 1, parts: []),
      PdfChapter(title: 'Two', first: 2, last: 8, parts: [
        PdfChapter(title: 'Two a', first: 2, last: 4, parts: []),
        PdfChapter(title: 'Two b', first: 5, last: 8, parts: []),
      ]),
    ];
    final rows = contentsRows(chapters, [6, 7, 8]);
    expect(rows, [(title: 'Two', depth: 0, page: 6), (title: 'Two b', depth: 1, page: 6)]);
    final all = contentsRows(chapters, [for (var page = 0; page < 9; page++) page]);
    expect([for (final page in [0, 2, 4, 5, 8]) all[currentRow(all, page)!].title], ['One', 'Two a', 'Two a', 'Two b', 'Two b']);
    expect(currentRow(rows, 0), isNull);
  });
}
