import 'dart:math' as math;

typedef PdfPageSize = ({double width, double height});
typedef PdfPlace = ({int page, double down, double across, double zoom});
typedef PdfSpot = ({int index, double left, double top, double width, double height});

const pdfMinZoom = 0.3;
const pdfMaxZoom = 8.0;

class PdfLayout {
  PdfLayout(this.pages, List<PdfPageSize> sizes) : _starts = List.filled(pages.length + 1, 0), _heights = [
    for (final size in sizes) pageWidth * (size.width > 0 && size.height > 0 ? size.height / size.width : 1.414),
  ] {
    for (var i = 0; i < pages.length; i++) {
      _starts[i + 1] = _starts[i] + gap + _heights[i];
    }
  }

  static const gap = 12 / 540;
  static const pageWidth = 1 - 2 * gap;

  final List<int> pages;
  final List<double> _starts;
  final List<double> _heights;

  late final double shortestPageHeight = _heights.reduce(math.min);

  double get height => _starts.last + gap;

  int indexAt(double y) {
    var low = 0;
    var high = pages.length - 1;
    while (low < high) {
      final middle = (low + high + 1) ~/ 2;
      if (_starts[middle] <= y) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return low;
  }

  double slotTop(int index) => _starts[index];
  double slotHeight(int index) => gap + _heights[index];
  double pageTop(int index) => _starts[index] + gap;
  double pageHeight(int index) => _heights[index];

  int? indexOf(int page) {
    var low = 0;
    var high = pages.length - 1;
    while (low <= high) {
      final middle = (low + high) ~/ 2;
      if (pages[middle] == page) return middle;
      if (pages[middle] < page) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return null;
  }
}

class PdfScroll {
  PdfScroll(this.layout, PdfPlace place, {required this.width, required this.height}) {
    goTo(place);
  }

  final PdfLayout layout;
  double width;
  double height;
  double zoom = 1;
  double _x = 0;
  double _y = 0;

  double get _scale => zoom * width;

  double get _side => math.max(0, (width - _scale) / 2);

  void goTo(PdfPlace place) {
    zoom = place.zoom.clamp(pdfMinZoom, pdfMaxZoom);
    final index = layout.indexOf(place.page) ?? 0;
    _y = layout.slotTop(index) + place.down * layout.slotHeight(index);
    _x = place.across;
    _clamp();
  }

  PdfPlace get place {
    final index = layout.indexAt(_y);
    return (
      page: layout.pages[index],
      down: ((_y - layout.slotTop(index)) / layout.slotHeight(index)).clamp(0.0, 1.0),
      across: _x.clamp(0.0, 1.0),
      zoom: zoom,
    );
  }

  void column(double pageWidth, double shownWidth, double shownHeight, double left, double top) {
    width = shownWidth;
    height = shownHeight;
    zoom = pageWidth / width;
    _x = left / pageWidth;
    _y = top / pageWidth;
  }

  void resize(double nextWidth, double nextHeight) {
    width = nextWidth;
    height = nextHeight;
    _clamp();
  }

  bool scrollBy(double dx, double dy) {
    final (x, y) = (_x, _y);
    _x += dx / _scale;
    _y += dy / _scale;
    _clamp();
    return x != _x || y != _y;
  }

  bool reveal(int index, ({double left, double top, double right, double bottom}) part) {
    final spot = this.spot(index);
    final left = spot.left + part.left * spot.width;
    final right = spot.left + part.right * spot.width;
    final top = spot.top + part.top * spot.height;
    final bottom = spot.top + part.bottom * spot.height;
    final dy = top < 0 || bottom > height ? top - height / 3 : 0.0;
    final dx = left < 0 || right > width ? (left + right - width) / 2 : 0.0;
    return scrollBy(dx, dy);
  }

  bool zoomAt(double x, double y, double factor) {
    final before = zoom;
    final atX = _x + (x - _side) / _scale;
    final atY = _y + y / _scale;
    zoom = (zoom * factor).clamp(pdfMinZoom, pdfMaxZoom);
    _x = atX - (x - _side) / _scale;
    _y = atY - y / _scale;
    _clamp();
    return zoom != before;
  }

  void _clamp() {
    _x = _x.clamp(0.0, math.max(0.0, 1 - width / _scale));
    _y = _y.clamp(0.0, math.max(0.0, layout.height - height / _scale));
  }

  PdfSpot spot(int index) => (
    index: index,
    left: _side + (PdfLayout.gap - _x) * _scale,
    top: (layout.pageTop(index) - _y) * _scale,
    width: PdfLayout.pageWidth * _scale,
    height: layout.pageHeight(index) * _scale,
  );

  List<PdfSpot> get visible {
    final spots = <PdfSpot>[];
    for (var i = layout.indexAt(_y); i < layout.pages.length; i++) {
      final next = spot(i);
      if (next.top >= height) break;
      if (next.top + next.height > 0) spots.add(next);
    }
    return spots;
  }

  int get currentIndex {
    var best = layout.indexAt(_y);
    var most = 0.0;
    for (final spot in visible) {
      final shown = (math.min(height, spot.top + spot.height) - math.max(0, spot.top)) / math.min(height, spot.height);
      if (shown > most + 0.001) {
        most = shown;
        best = spot.index;
      }
    }
    return best;
  }

  int get currentPage => layout.pages[currentIndex];
}

List<int> pdfPageList(Iterable<({int first, int count})> parts, int pageCount) => [
  for (final part in parts)
    for (var page = part.first; page < part.first + part.count && page < pageCount; page++) page,
];
