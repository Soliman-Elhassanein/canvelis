import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:flutter_test/flutter_test.dart';

PdfHeading _at(int depth, String title, int? page, {bool midPage = false}) =>
    (depth: depth, title: title, page: page, midPage: midPage);

List<String> _spans(List<PdfChapter> chapters) => [
  for (final chapter in chapters) ...[
    '${chapter.title} ${pageSpan(chapter.first, chapter.last)}',
    for (final part in _spans(chapter.parts)) '- $part',
  ],
];

void main() {
  test('a chapter ends before the next heading of its level, or on its page when that starts lower down', () {
    final chapters = pdfChapters((pageCount: 20, signed: false, headings: [
      _at(0, 'One', 0),
      _at(1, 'a', 0),
      _at(1, 'b', 2, midPage: true),
      _at(0, ' Two\n words ', 5),
      _at(1, 'c', 5),
      _at(0, 'Three', 9, midPage: true),
      _at(0, '', 9, midPage: true),
    ]));
    expect(_spans(chapters), [
      'One 1–5', '- a 1–3', '- b 3–5', 'Two words 6–10', '- c 6–10', 'Three 10', 'Page 10 10–20',
    ]);
  });

  test('headings without a page take the page of their first part or are left out', () {
    final chapters = pdfChapters((pageCount: 10, signed: false, headings: [
      _at(0, 'Part', null),
      _at(1, 'a', 3),
      _at(0, 'Website', null),
      _at(0, 'Past the end', 10),
    ]));
    expect(_spans(chapters), ['Part 4–10', '- a 4–10']);
  });

  test('headings out of order never give an empty or backward chapter', () {
    final chapters = pdfChapters((pageCount: 10, signed: false, headings: [
      _at(0, 'Late', 6),
      _at(1, 'deep', 8),
      _at(0, 'Early', 2),
    ]));
    expect(_spans(chapters), ['Late 7–9', '- deep 9', 'Early 3–10']);
  });

  group('ticks', () {
    final chapters = pdfChapters((pageCount: 20, signed: false, headings: [
      _at(0, 'One', 0),
      _at(1, 'a', 2),
      _at(1, 'b', 4),
      _at(0, 'Two', 8),
      _at(0, 'Three', 12),
    ]));
    final [one, two, three] = chapters;

    List<PdfPages> pages(Set<PdfChapter> ticked) => chapterPages(pickedChapters(chapters, ticked));

    test('a chapter follows its parts, and its parts follow it', () {
      final a = toggleChapter(one.parts.first, {});
      expect(chapterTicked(one, a), isNull);
      expect(pages(a), [(first: 2, count: 2)]);
      final all = toggleChapter(one, a);
      expect(one.parts.map((part) => chapterTicked(part, all)), [true, true]);
      expect(pickedChapters(chapters, all), [one]);
      expect(pages(all), [(first: 0, count: 8)], reason: 'pages before the first part belong to the chapter');
      expect(toggleChapter(one, all), isEmpty);
    });

    test('neighbours join into one run of pages and gaps stay out', () {
      expect(pages({...one.leaves, two}), [(first: 0, count: 12)]);
      expect(pages({...one.leaves, three}), [(first: 0, count: 8), (first: 12, count: 8)]);
      expect(countPages(pages({...one.leaves, three})), 16);
    });
  });

  test('typed pages must lie in the PDF and run forward', () {
    expect(typedPages('75', '100', 100), (first: 74, count: 26));
    expect(typedPages('3', '3', 3), (first: 2, count: 1));
    for (final (from, to) in [('0', '3'), ('3', '2'), ('1', '101'), ('', '5'), ('1', '')]) {
      expect(typedPages(from, to, 100), isNull, reason: '$from–$to');
    }
  });
}
