import 'package:canvelis/canvas/app/pdf_layout.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final layout = PdfLayout([4, 5, 6, 40, 41], [
    (width: 600, height: 800),
    (width: 800, height: 600),
    (width: 0, height: 0),
    (width: 300, height: 400),
    (width: 600, height: 800),
  ]);
  PdfScroll at(PdfPlace place, {double width = 540, double height = 500}) =>
      PdfScroll(layout, place, width: width, height: height);

  test('the shortest page in a mixed column excludes the gaps', () {
    expect(layout.shortestPageHeight * 540, closeTo(387, .001));
  });

  test('a column locates first, middle and last pages at canvas scales', () {
    final book = PdfLayout(List.generate(500, (i) => i), List.filled(500, (width: 516, height: 730)));
    final scroll = PdfScroll(book, (page: 0, across: 0, down: 0, zoom: 1), width: 540, height: 500);
    for (final i in [0, 249, 499]) {
      for (final k in [1.0, 100.0]) {
        scroll.column(540 * k, 300, 500, 50 * k, (742 * i + 20) * k);
        final page = scroll.visible.single;
        expect(page.index, i);
        expect(page.top, closeTo(-8 * k, 0.00001));
        expect(page.left, closeTo(-38 * k, 0.00001));
      }
    }
    scroll.column(5.4, 5.4, 74.2, 0, 0);
    expect(scroll.visible.map((spot) => spot.index), List.generate(10, (i) => i));
  });

  test('a place survives being shown, at any size of window', () {
    for (final place in [
      (page: 4, down: 0.0, across: 0.0, zoom: 1.0),
      (page: 5, down: 0.4, across: 0.3, zoom: 2.0),
      (page: 40, down: 0.02, across: 0.0, zoom: 0.3),
      (page: 6, down: 0.9, across: 0.5, zoom: 8.0),
    ]) {
      for (final width in [240.0, 540.0, 1900.0]) {
        final again = at(place, width: width, height: 50).place;
        expect(again.page, place.page);
        expect(again.down, closeTo(place.down, 1e-9));
        expect(again.across, closeTo(place.across, 1e-9));
        expect(again.zoom, place.zoom);
      }
    }
  });

  test('a wider window keeps the same line at the top', () {
    final scroll = at((page: 5, down: 0.5, across: 0, zoom: 1));
    final before = scroll.place;
    scroll.resize(900, 300);
    expect(scroll.place, before);
  });

  test('zooming keeps the point under the pointer still', () {
    final scroll = at((page: 5, down: 0.5, across: 0, zoom: 1.5))..scrollBy(60, 0);
    ({double x, double y}) under(double x, double y) {
      final spot = scroll.spot(1);
      return (x: (x - spot.left) / spot.width, y: (y - spot.top) / spot.height);
    }

    final before = under(200, 100);
    scroll.zoomAt(200, 100, 2);
    expect(under(200, 100).x, closeTo(before.x, 1e-9));
    expect(under(200, 100).y, closeTo(before.y, 1e-9));
    scroll.zoomAt(200, 100, 1000);
    expect(scroll.zoom, pdfMaxZoom);
    scroll.zoomAt(200, 100, 0);
    expect(scroll.zoom, pdfMinZoom);
  });

  test('scrolling stops at both ends and a page smaller than the window stays centred', () {
    final scroll = at((page: 4, down: 0, across: 0, zoom: 1));
    expect(scroll.scrollBy(0, -50), isFalse);
    expect(scroll.scrollBy(50, 0), isFalse);
    expect(scroll.scrollBy(0, 1e9), isTrue);
    final last = scroll.visible.last;
    expect(last.index, 4);
    expect(last.top + last.height, closeTo(500 - 12, 1e-6));
    scroll.zoomAt(0, 0, 0.5);
    final spot = scroll.visible.first;
    expect(spot.left, closeTo((540 - spot.width) / 2, 1e-6));
  });

  test('the shown page number is the page that fills most of the window', () {
    final scroll = at((page: 4, down: 0, across: 0, zoom: 1));
    expect(scroll.currentPage, 4);
    scroll.goTo((page: 40, down: 0, across: 0, zoom: 1));
    expect(scroll.currentPage, 40);
    scroll.goTo((page: 6, down: 0.95, across: 0, zoom: 1));
    expect(scroll.currentPage, 40);
  });

  test('a page that is not shown starts at the first chosen page', () {
    expect(at((page: 17, down: 0, across: 0, zoom: 1)).place.page, 4);
  });

  test('chosen pages past the end of the book are left out', () {
    expect(pdfPageList([(first: 0, count: 2), (first: 8, count: 5)], 10), [0, 1, 8, 9]);
  });
}
