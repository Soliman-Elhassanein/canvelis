import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data' as typed;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_selection.dart';
import '../canvas/app/pdf_text.dart';
import '../screens/brush_cursor.dart' show eraserCursorDiameterPx;
import '../theme/brand.dart';
import '../updates/update_platform.dart' show openUpdateTarget;
import 'embed_clipboard.dart';
import 'open_pdf.dart';
import 'pdf_finder.dart';
import 'pdf_picker.dart';
import 'pdf_rasters.dart';

part 'pdf_marking.dart';

class PdfChrome extends ChangeNotifier {
  void changed() => notifyListeners();
}

class PdfReading extends ChangeNotifier {
  PdfReading({required this.pdf, required this.parts, required this._place, required this.onSettled, required this.onPick, required this.find,
      required PdfMarkStore marks, this.embedId, this.onSelectionChanged}) {
    marking = PdfMarking(this, marks);
    pdf.addListener(_opened);
  }

  static const settleTime = Duration(milliseconds: 200);

  final OpenPdf pdf;
  final List<PdfPages> parts;
  final void Function(PdfPlace place) onSettled;
  final VoidCallback onPick;

  /// The PDF embed this reading belongs to, when known.
  final int? embedId;

  /// Called when the published text selection changes.
  ///
  /// The payload uses the surface selection schema: `embed_id` plus `pages`,
  /// where every page carries its PDF page index, selected text, and line
  /// rectangles in normalized `0..1` page coordinates (see [PdfPart]).
  /// A null payload means the selection was cleared.
  final void Function(Map<String, dynamic>? selection)? onSelectionChanged;

  String? _publishedSelection;
  bool _disposed = false;
  final viewKey = GlobalKey();
  final focus = FocusNode(debugLabel: 'PDF pages');
  late final PdfMarking marking;

  PdfPlace _place;
  PdfScroll? _scroll;
  Size _size = Size.zero;
  double _pixelRatio = 1;
  double _drawnScale = 0;
  Timer? _settle;

  PdfScroll? get scroll => _scroll;

  PdfPlace get place => _scroll?.place ?? _place;

  double get pixelRatio => _pixelRatio;

  bool _enlarged = false;
  bool get enlarged => _enlarged;

  double get width => _size.width;

  int get page => _scroll?.currentPage ?? _place.page;

  final chrome = PdfChrome();
  bool _panelOpen = false;
  bool get panelOpen => _panelOpen;
  set panelOpen(bool open) {
    _panelOpen = open;
    if (open) picker.clear();
    chrome.changed();
  }

  bool _panelMarks = false;
  bool get panelMarks => _panelMarks;
  set panelMarks(bool marks) {
    _panelMarks = marks;
    chrome.changed();
  }

  PdfFinder? _finder;
  PdfFinder? get finder => _finder;

  final VoidCallback find;

  void openFinder(ValueChanged<Rect> showWindow) {
    final pages = _scroll?.layout.pages;
    if (_finder != null || pages == null) return;
    _finder = PdfFinder(path: pdf.path, pages: pages, startPage: () => page, show: (match) {
      reveal(match.page, match.lines);
      if (column) return;
      final scroll = _scroll!;
      final spot = spotOf(scroll.layout.indexOf(match.page)!);
      if (spot == null || match.lines.isEmpty) return;
      final page = Rect.fromLTWH(spot.left, spot.top - scroll.height, spot.width, spot.height);
      final hit = pdfPartRect(match.lines.first, page);
      showWindow((hit.topLeft / scroll.width) & (hit.size / scroll.width));
    })..addListener(notifyListeners);
  }

  void closeFinder() {
    _finder?.dispose();
    _finder = null;
    notifyListeners();
  }

  void reveal(int page, List<PdfPart> lines) {
    final scroll = _scroll;
    final index = scroll?.layout.indexOf(page);
    if (index == null) return;
    if (lines.isEmpty) return goTo(page);
    if (column) return _jump(index, line: lines.first);
    if (scroll!.reveal(index, lines.first)) _moved();
  }

  late final picker = PdfPicker(
    read: (index) => pdf.text(_scroll!.layout.pages[index]),
    changed: () {
      redraw();
      _notifySelection();
    },
    picked: (text) => unawaited(offerSelectedText(text)),
  );

  /// The current selection in surface-selection form, or null when empty.
  Map<String, dynamic>? get selectionPayload {
    final current = _scroll;
    final id = embedId;
    if (current == null || id == null || picker.isEmpty) return null;
    final pages = <Map<String, dynamic>>[];
    for (final index in picker.spans.keys) {
      final lines = picker.lines[index] ?? const <PdfPart>[];
      pages.add({
        'page': current.layout.pages[index],
        'text': picker.textOn(index),
        'rects': [
          for (final line in lines) [line.left, line.top, line.right, line.bottom],
        ],
      });
    }
    if (pages.isEmpty) return null;
    return {'embed_id': id, 'pages': pages};
  }

  void _notifySelection() {
    if (_disposed) return;
    final callback = onSelectionChanged;
    if (callback == null) return;
    final payload = selectionPayload;
    final encoded = payload == null ? '' : jsonEncode(payload);
    if (encoded == _publishedSelection) return;
    _publishedSelection = encoded;
    callback(payload);
  }

  List<({int page, String text})> get pickedTexts => [
    for (final index in picker.spans.keys) (page: _scroll!.layout.pages[index], text: picker.textOn(index)),
  ];

  ({int page, String text}) get textFromPicked {
    final (:index, :text) = picker.textFromStart;
    return (page: _scroll!.layout.pages[index], text: text);
  }

  PdfAt? placeAt(Offset at) {
    final spots = _scroll?.visible;
    if (spots == null || spots.isEmpty) return null;
    double away(PdfSpot spot) => math.max(spot.top - at.dy, at.dy - spot.top - spot.height);
    final spot = spots.reduce((a, b) => away(b) < away(a) ? b : a);
    return (index: spot.index, x: (at.dx - spot.left) / spot.width, y: (at.dy - spot.top) / spot.height);
  }

  PdfSpot? spotOf(int index) => _scroll?.visible.where((spot) => spot.index == index).firstOrNull;

  PdfAt? placeOn(Offset at) => switch (placeAt(at)) {
    final place? when place.x >= 0 && place.x <= 1 && place.y >= 0 && place.y <= 1 => place,
    _ => null,
  };

  void redraw() {
    if (!_disposed) notifyListeners();
  }

  void pick(Offset at, {bool words = false}) {
    final place = placeAt(at);
    if (place == null) return;
    onPick();
    picker.begin(place, words: words);
  }

  Future<void> pickWordOrAddNote(Offset at) async {
    final place = placeOn(at);
    if (place == null) return;
    final word = await picker.hasTextAt(place);
    if (_disposed || picker.picking || marking.note != null || marking.commenting) return;
    if (!word) return marking.addNoteAt(place);
    onPick();
    picker
      ..begin(place, words: true)
      ..finish();
  }

  Timer? _edge;
  Offset _pointer = Offset.zero;
  double _past = 0;
  ({Duration time, Offset at})? _lastClick;

  void stopPicking() {
    _edge?.cancel();
    _edge = null;
  }

  void breakDoubleTap() => _lastClick = null;

  void cancelPicking() {
    stopPicking();
    _lastClick = null;
    picker.clear();
  }

  bool pressNote(Offset at, int pointer) {
    if (!marking.pressNote(at, pointer)) return false;
    _lastClick = null;
    return true;
  }

  void dragPick(Offset start, Offset to, {double? viewportHeight, ValueChanged<double>? pan}) {
    if (!picker.picking) {
      if ((to - start).distance < 3) return;
      pick(start);
    }
    pickTo(to);
    _pointer = to + (columnView?.topLeft ?? Offset.zero);
    final bottom = (viewportHeight ?? _size.height) - 24;
    _past = _pointer.dy < 24 ? _pointer.dy - 24 : _pointer.dy > bottom ? _pointer.dy - bottom : 0;
    if (_past == 0) return stopPicking();
    _edge ??= Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (pan == null) {
        scrollBy(0, _past / 4);
      } else {
        pan(_past / 4);
      }
      pickTo(_pointer - (columnView?.topLeft ?? Offset.zero));
    });
  }

  void click(Offset at, Duration time, {required bool twice, required bool links}) {
    final last = _lastClick;
    _lastClick = (time: time, at: at);
    if (twice && last != null && time - last.time < kDoubleTapTimeout && (at - last.at).distance < 8) {
      unawaited(pickWordOrAddNote(at));
    } else {
      picker.clear();
      marking.openMark(at);
      if (links && marking.edit == null) followLink(at);
    }
  }

  void pickTo(Offset at) {
    final place = placeAt(at);
    if (place != null) picker.extend(place);
  }

  Iterable<({Rect rect, PdfLink link})> get visibleLinks sync* {
    final scroll = _scroll;
    if (scroll == null) return;
    for (final spot in scroll.visible) {
      final page = scroll.layout.pages[spot.index];
      for (final link in pdf.links[page] ?? const <PdfLink>[]) {
        if (link.page case final target? when scroll.layout.indexOf(target) == null) continue;
        final sheet = Rect.fromLTWH(spot.left, spot.top, spot.width, spot.height);
        final rect = pdfPartRect(link.bounds, sheet).intersect(sheet);
        if (!rect.isEmpty) yield (rect: rect, link: link);
      }
    }
  }

  void followLink(Offset at) {
    final link = visibleLinks.where((hit) => hit.rect.contains(at)).lastOrNull?.link;
    if (link?.page case final page?) goTo(page);
    if (link?.address case final address?) unawaited(openUpdateTarget(address.toString()));
  }

  Rect? Function()? sheetClip;

  Rect? get noteRect {
    final note = marking.note;
    final spot = note == null ? null : spotOf(note.at.index);
    if (spot == null) return null;
    final side = pdfNoteSide * spot.width / pdf.contents!.sizes[_scroll!.layout.pages[spot.index]].width;
    final rect = Rect.fromLTWH(spot.left + note!.at.x * spot.width, spot.top + note.at.y * spot.height, side, side);
    final view = Offset.zero & _size;
    return rect.overlaps(view) ? rect.intersect(view) : null;
  }

  Rect? get editRect {
    final mark = marking.edit;
    if (mark == null) return null;
    final spot = spotOf(marking.editIndex!);
    if (spot == null) return null;
    final size = pdf.contents!.sizes[_scroll!.layout.pages[spot.index]];
    final page = Rect.fromLTWH(spot.left, spot.top, spot.width, spot.height);
    final rect = pdfPartRect(mark.boundsOn(size), page).inflate(mark is PdfInkMark ? mark.width * spot.width / 2 : 0);
    final view = Offset.zero & _size;
    return rect.overlaps(view) ? rect.intersect(view) : null;
  }

  Rect? get pickedRect {
    final view = Offset.zero & _size;
    final shown = [
      for (final spot in _scroll?.visible ?? const <PdfSpot>[])
        for (final line in picker.lines[spot.index] ?? const <PdfPart>[])
          if (pdfPartRect(line, Rect.fromLTWH(spot.left, spot.top, spot.width, spot.height)) case final rect
              when rect.overlaps(view)) rect.intersect(view),
    ];
    if (shown.isEmpty) return null;
    return Rect.fromLTRB(shown.first.left, shown.first.top, shown.first.right, shown.last.bottom);
  }

  void _opened() {
    _start();
    notifyListeners();
  }

  void _start() {
    final contents = pdf.contents;
    if (_scroll != null || contents == null || _size.isEmpty) return;
    _scroll = PdfScroll(pdfLayoutOf(parts, contents.sizes), _place, width: _size.width, height: _size.height);
    if (column || overflow) pdf.rasters!.addListener(redraw);
    if (column) _placeColumn();
    for (final move in _early) {
      _unsaved = move(_scroll!) || _unsaved;
    }
    _early.clear();
    _drawnScale = _scale;
    _follow();
  }

  final _early = <bool Function(PdfScroll)>[];

  bool get drawn => _scroll?.visible.every((spot) => pdf.rasters!.whole(_scroll!.layout.pages[spot.index], 1) != null) ?? false;

  double get _scale => (_scroll?.zoom ?? 1) * _size.width * _pixelRatio;

  Rect? _column;
  Offset _inset = Offset.zero;
  bool get column => _column != null;
  Rect? get columnView => column && !_size.isEmpty ? (_column!.topLeft + _inset) & _size : null;

  bool _overflow = false;
  bool get overflow => _overflow;
  set overflow(bool value) {
    if (_overflow == value) return;
    _overflow = value;
    if (column || _scroll == null) return;
    if (value) {
      pdf.rasters!.addListener(redraw);
    } else {
      pdf.rasters?.removeListener(redraw);
    }
  }

  void Function(Rect page, Rect? line)? jumpColumn;

  void _jump(int index, {PdfPart? line, double down = 0}) {
    final rect = _column!;
    final layout = _scroll!.layout;
    final sheet = Rect.fromLTWH(rect.left + PdfLayout.gap * rect.width, rect.top + layout.pageTop(index) * rect.width,
        PdfLayout.pageWidth * rect.width, layout.pageHeight(index) * rect.width);
    jumpColumn?.call(sheet.translate(0, down * sheet.height), line == null ? null : pdfPartRect(line, sheet));
  }

  void hideColumn(Rect rect) {
    if (!column) return;
    _column = rect;
    if (_size.isEmpty) return;
    _size = Size.zero;
    stopPicking();
    _settle?.cancel();
    _settle = null;
    pdf.rasters?.release(this);
  }

  void showColumn(Rect rect, Rect visible, double ratio) {
    overflow = false;
    final inset = visible.topLeft - rect.topLeft;
    if (rect == _column && _size == visible.size && _inset == inset && _pixelRatio == ratio) return;
    if (!column && _scroll != null) {
      settleNow();
      _place = place;
      pdf.rasters!.addListener(redraw);
    }
    _column = rect;
    _inset = inset;
    _size = visible.size;
    _pixelRatio = ratio;
    if (_scroll == null) return _start();
    _placeColumn();
    _follow();
  }

  void _placeColumn() => _scroll!.column(_column!.width, _size.width, _size.height, _inset.dx, _inset.dy);

  void show(Size size, double pixelRatio, {bool enlarged = false}) {
    if (column) {
      pdf.rasters?.removeListener(redraw);
      _column = null;
      _scroll = null;
      _size = Size.zero;
    }
    _enlarged = enlarged;
    if (size == _size && pixelRatio == _pixelRatio || size.isEmpty) return;
    _size = size;
    _pixelRatio = pixelRatio;
    if (_scroll case final scroll?) {
      scroll.resize(size.width, size.height);
      _follow();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      _start();
    }
  }

  void wheel(PointerScrollEvent event) {
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isMetaPressed) {
      return zoomAt(event.localPosition, math.exp(-event.scrollDelta.dy / 200));
    }
    final by = event.scrollDelta;
    keys.isShiftPressed && by.dx == 0 ? scrollBy(by.dy, 0) : scrollBy(by.dx, by.dy);
  }

  void scrollBy(double dx, double dy) {
    if (column || marking.notePointer != null) return;
    if (_scroll == null) return _early.add((scroll) => scroll.scrollBy(dx, dy));
    if (_scroll?.scrollBy(dx, dy) ?? false) _moved();
  }

  void closeOffscreenPopups() {
    if (marking.note != null && noteRect == null) marking.keepNote();
    if (marking.edit != null && editRect == null) marking.dismiss();
  }

  void closePopups() {
    marking.closePopups();
    picker.clear();
  }

  void zoomAt(Offset at, double factor) {
    if (column || marking.notePointer != null) return;
    if (_scroll == null) return _early.add((scroll) => scroll.zoomAt(at.dx, at.dy, factor));
    final zoomed = _scroll!.zoomAt(at.dx, at.dy, factor);
    if (zoomed || (factor - 1).abs() > 1e-9) closePopups();
    if (zoomed) _moved();
  }

  void goTo(int page, {double down = 0}) {
    if (column) {
      final index = _scroll?.layout.indexOf(page);
      if (index != null) _jump(index, down: down);
      return;
    }
    final next = (page: page, down: down, across: place.across, zoom: place.zoom);
    if (_scroll case final scroll?) {
      scroll.goTo(next);
      _moved();
    } else {
      _place = next;
    }
  }

  bool _unsaved = false;

  void _moved() {
    closeOffscreenPopups();
    _unsaved = true;
    _follow();
    notifyListeners();
  }

  void _follow() {
    _want();
    _settle?.cancel();
    _settle = Timer(settleTime, _settled);
  }

  void _settled() {
    _settle = null;
    if (_drawnScale != _scale) {
      _drawnScale = _scale;
      _want();
      notifyListeners();
    }
    if (column || !_unsaved) return;
    _unsaved = false;
    onSettled(place);
  }

  void settleNow() {
    if (_settle == null) return;
    _settle!.cancel();
    _settled();
  }

  bool _parked = false;

  void setParked(bool parked) {
    if (_parked == parked) return;
    _parked = parked;
    if (parked) {
      pdf.rasters?.release(this);
    } else {
      _want();
    }
  }

  void _want() {
    if (_parked) return;
    final scroll = _scroll;
    final rasters = pdf.rasters;
    if (scroll == null || rasters == null || _drawnScale <= 0 || _size.isEmpty) return;
    final scaling = column && _scale != _drawnScale;
    final width = math.max(1, (PdfLayout.pageWidth * _drawnScale).round());
    final spots = scroll.visible;
    final pages = [for (final spot in spots) scroll.layout.pages[spot.index]];
    pdf.wantMarks(pages);
    pdf.wantLinks(pages);
    rasters.want(this, [
      for (final spot in spots)
        if (!scaling || rasters.whole(scroll.layout.pages[spot.index], width) != null)
          rasters.wholeKey(scroll.layout.pages[spot.index], width),
      if (_drawnScale == _scale)
        for (final spot in spots) ...tilesOf(scroll, spot, rasters, _pixelRatio),
    ], trim: column, near: [
      if (!scaling && spots.isNotEmpty)
        for (final near in [spots.last.index + 1, spots.first.index - 1])
          if (near >= 0 && near < scroll.layout.pages.length) rasters.wholeKey(scroll.layout.pages[near], width),
    ]);
  }

  @override
  void dispose() {
    overflow = false;
    if (column) {
      _settle?.cancel();
      pdf.rasters?.removeListener(redraw);
    } else {
      settleNow();
    }
    stopPicking();
    _disposed = true;
    _finder?.dispose();
    pdf
      ..removeListener(_opened)
      ..rasters?.release(this);
    chrome.dispose();
    focus.dispose();
    super.dispose();
  }
}

Rect pdfPartRect(PdfPart part, Rect page) => Rect.fromLTRB(
  page.left + part.left * page.width,
  page.top + part.top * page.height,
  page.left + part.right * page.width,
  page.top + part.bottom * page.height,
);

PdfLayout pdfLayoutOf(List<PdfPages> parts, List<PdfPageSize> sizes) {
  final pages = pdfPageList(parts, sizes.length);
  final shown = pages.isEmpty ? [for (var page = 0; page < sizes.length; page++) page] : pages;
  return PdfLayout(shown, [for (final page in shown) sizes[page]]);
}

List<PdfRasterKey> tilesOf(PdfScroll scroll, PdfSpot spot, PdfRasters rasters, double pixelRatio) {
  final page = scroll.layout.pages[spot.index];
  final width = math.max(1, (spot.width * pixelRatio).round());
  if (rasters.wholeWidth(page, width) >= width || width > 0x7fffffff) return const [];
  final height = rasters.heightOf(page, width);
  if (height > 0x7fffffff) return const [];
  int tile(double at, int side) => (at * pixelRatio).clamp(0, side - 1).toInt() ~/ pdfTileSide;
  return [
    for (var row = tile(-spot.top, height); row <= tile(scroll.height - spot.top, height); row++)
      for (var column = tile(-spot.left, width); column <= tile(scroll.width - spot.left, width); column++)
        (page: page, width: width, column: column, row: row),
  ];
}
