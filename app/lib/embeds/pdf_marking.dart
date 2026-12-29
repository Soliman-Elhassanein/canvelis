part of 'pdf_reading.dart';

typedef PdfPen = ({int color, double width, bool highlighter});

class PdfNote {
  PdfNote({required this.at, required this.inCanvas, this.existing, this.locked = false});

  final PdfAt at;
  final bool inCanvas;
  final bool locked;
  final PdfNoteMark? existing;
  late String typed = existing?.text ?? '';

  bool get readOnly => existing != null && !inCanvas && (locked || !existing!.ours);
}

abstract interface class PdfMarkStore {
  List<PdfChange> canvasMarks();
  bool changeCanvasMarks(List<PdfChange> changes);
  void recordPdfChanges(List<PdfChange> changes);
  bool get marksStay;
}

class PdfMarking {
  PdfMarking(this._reading, this._store);

  final PdfReading _reading;
  final PdfMarkStore _store;
  List<RRect> Function()? eraseShields;

  late Map<int, List<PdfMark>> _canvas = _byPage();
  ({int index, PdfPen pen, double scale, List<PdfPoint> points})? _stroke;
  final _erased = <PdfChange>[];
  final _erasedIds = <String>{};
  PdfNote? _note;
  ({int index, PdfMark mark, bool inCanvas, bool comment})? _edit;
  ({PdfNote note, Offset grip, int pointer})? _press;
  PdfAt? _destination;

  PdfMark? get edit => _edit?.mark;
  String typedComment = '';
  bool get commenting => _edit?.comment ?? false;
  bool get commentReadOnly => _edit?.inCanvas == false && (!edit!.ours || _reading.pdf.contents!.readOnly);
  int? get editIndex => _edit?.index;
  int? get notePointer => _press?.pointer;
  bool get dragging => _destination != null;

  PdfAt? get noteDestination {
    final at = _destination;
    if (at == null || !_press!.note.inCanvas) return at;
    final places = typed.Float32List.fromList([at.x, at.y]);
    return (index: at.index, x: places.first, y: places.last);
  }

  PdfNote? get note => _note;

  bool get stay => _store.marksStay;

  Map<int, List<PdfMark>> _byPage() {
    final pages = <int, List<PdfMark>>{};
    for (final PdfChange(:page, :mark) in _store.canvasMarks()) {
      (pages[page] ??= []).add(mark);
    }
    return pages;
  }

  void reread() {
    _edit = null;
    _press = null;
    _destination = null;
    _canvas = _byPage();
    _reading.redraw();
  }

  Iterable<PdfMark> canvasMarksOn(int page) =>
      (_canvas[page] ?? const <PdfMark>[]).where((mark) => !_erasedIds.contains(mark.id));

  Iterable<PdfMark> drawnOver(int page) => [
    for (final mark in _pdfMarksOn(page).whereType<PdfNoteMark>())
      if (mark.ours && !_moving(mark, false)) mark,
    for (final mark in canvasMarksOn(page))
      if (!_moving(mark, true)) mark,
    for (final fresh in _reading.pdf.pendingOverlays)
      if (fresh.page == page && (fresh.mark is! PdfNoteMark || _reading.pdf.marks[page] == null)) fresh.mark,
    if (_destination case final at? when _pageAt(at.index) == page) _movedNote(_press!.note, at),
    if (_stroke case final stroke? when _pageAt(stroke.index) == page) _markOf(stroke, stroke.points),
  ];

  int _pageAt(int index) => _reading.scroll!.layout.pages[index];

  void _change(List<PdfChange> changes, {required bool inCanvas}) {
    if (changes.isEmpty) return;
    if (inCanvas) {
      if (_store.changeCanvasMarks(changes)) reread();
    } else {
      _reading.pdf.change(changes);
      _store.recordPdfChanges(changes);
    }
  }

  bool startStroke(Offset at, PdfPen pen) {
    final place = _reading.placeOn(at);
    if (place == null) return false;
    final spot = _reading.spotOf(place.index)!;
    _stroke = (index: place.index, pen: pen, scale: 1 / spot.width, points: [(x: place.x, y: place.y)]);
    _reading.redraw();
    return true;
  }

  void moveStroke(Offset at) {
    final stroke = _stroke;
    final spot = stroke == null ? null : _reading.spotOf(stroke.index);
    if (spot == null) return;
    final point = (
      x: ((at.dx - spot.left) / spot.width).clamp(0.0, 1.0),
      y: ((at.dy - spot.top) / spot.height).clamp(0.0, 1.0),
    );
    if (point == stroke!.points.last) return;
    stroke.points.add(point);
    _reading.redraw();
  }

  void endStroke() {
    final stroke = _stroke;
    _stroke = null;
    if (stroke == null) return;
    final (:width, :height) = _reading.pdf.contents!.sizes[_pageAt(stroke.index)];
    final points = smoothPdfInk(stroke.points, tolerance: stroke.scale / 5, shape: height / width);
    _change([AddPdfMark(_pageAt(stroke.index), _markOf(stroke, points, id: PdfMark.newId()))], inCanvas: stay);
    _reading.redraw();
  }

  void dropStroke() {
    _stroke = null;
    _reading.redraw();
  }

  static PdfInkMark _markOf(({int index, PdfPen pen, double scale, List<PdfPoint> points}) stroke, List<PdfPoint> points,
          {String id = ''}) =>
      PdfInkMark(
        id: id,
        color: stroke.pen.color,
        width: stroke.pen.width * stroke.scale,
        highlighter: stroke.pen.highlighter,
        strokes: [points],
      );

  Iterable<PdfMark> _touched(Offset at, Iterable<PdfMark> Function(int page) marks,
      {required double withinPx, List<RRect> shields = const []}) {
    final place = _reading.placeOn(at);
    if (place == null) return const [];
    final page = _pageAt(place.index);
    final size = _reading.pdf.contents!.sizes[page];
    final spot = _reading.spotOf(place.index)!;
    final within = withinPx * size.width / spot.width;
    final hits = marks(page).where((mark) => touchesPdfMark(mark, size, (x: place.x, y: place.y), within: within));
    if (shields.isEmpty) return hits;
    final area = Rect.fromCircle(center: at, radius: withinPx);
    if (!shields.any((card) => card.outerRect.overlaps(area))) return hits;
    final sheet = Rect.fromLTWH(spot.left, spot.top, spot.width, spot.height);
    return hits.where((mark) => _exposed(mark, size, sheet, at, withinPx, shields));
  }

  static bool _exposed(PdfMark mark, PdfPageSize size, Rect page, Offset at, double radius, List<RRect> shields) {
    if (mark is PdfInkMark) {
      final half = mark.width * page.width / 2;
      final reach = radius + half;
      const float32Epsilon = 1.0 / (1 << 23);
      final slack = 4 * float32Epsilon * page.longestSide;
      final covers = [for (final card in shields) card.deflate(half - slack)];
      for (final stroke in mark.strokes) {
        Offset? previous;
        for (final point in stroke) {
          final b = page.topLeft + Offset(point.x * page.width, point.y * page.height);
          final a = previous ?? b;
          previous = b;
          if (!Rect.fromPoints(a, b).inflate(reach).contains(at)) continue;
          if (a == b) {
            if ((at - b).distance <= reach && _visibleSpan(a, b, covers)) return true;
            continue;
          }
          final length = (b - a).distance;
          final along = (b - a) / length;
          final offset = at - a;
          final center = offset.dx * along.dx + offset.dy * along.dy;
          final across = offset.dx * along.dy - offset.dy * along.dx;
          if (across.abs() > reach) continue;
          final span = math.sqrt(reach * reach - across * across);
          final first = math.max(0.0, center - span);
          final last = math.min(length, center + span);
          if (first <= last && _visibleSpan(a + along * first, a + along * last, covers)) return true;
        }
      }
      return false;
    }

    final area = Rect.fromCircle(center: at, radius: radius);
    var open = Path()..addRect(area);
    for (final card in shields) {
      if (!card.outerRect.overlaps(area)) continue;
      open = Path.combine(PathOperation.difference, open, Path()..addRRect(card));
      if (open.getBounds().isEmpty) return false;
    }
    final parts = mark is PdfTextMark ? mark.lines : [mark.boundsOn(size)];
    return parts.any((part) {
      final rect = Path()..addRect(pdfPartRect(part, page));
      return !Path.combine(PathOperation.intersect, open, rect).getBounds().isEmpty;
    });
  }

  static bool _visibleSpan(Offset a, Offset b, List<RRect> covers) {
    if (covers.any((card) => card.contains(a) && card.contains(b))) return false;
    if (!covers.any((card) => card.contains(a)) || !covers.any((card) => card.contains(b))) return true;
    if ((b - a).distanceSquared < 1e-8) return false;
    final middle = (a + b) / 2;
    return _visibleSpan(a, middle, covers) || _visibleSpan(middle, b, covers);
  }

  Iterable<PdfMark> _pdfMarksOn(int page) => _reading.pdf.marks[page] ?? const [];

  void addInk(List<AddPdfMark> marks) => _change(marks, inCanvas: stay);

  bool _canRemove(PdfMark mark) => !_reading.pdf.contents!.readOnly && (mark.ours || mark.origin != null);

  bool get canRemoveNote => note?.readOnly == true && _canRemove(note!.existing!);
  bool get canRemoveComment => commentReadOnly && _canRemove(edit!);

  void removeNote() {
    final current = note!;
    if (!canRemoveNote) return;
    _openNote(null);
    _reading.focus.requestFocus();
    _change([RemovePdfMark(_pageAt(current.at.index), current.existing!)], inCanvas: false);
  }

  void collectErase(Offset at, double radius, Set<int> removed, Map<String, RemovePdfMark> erased) {
    final place = _reading.placeOn(at);
    if (place == null) return;
    final shields = eraseShields?.call() ?? const <RRect>[];
    for (final mark in _touched(at, _pdfMarksOn, withinPx: radius, shields: shields)) {
      if (_canRemove(mark)) erased[mark.key] = RemovePdfMark(_pageAt(place.index), mark);
    }
    for (final mark in _touched(at, canvasMarksOn, withinPx: radius, shields: shields)) {
      removed.add(int.parse(mark.id));
    }
  }

  void erase(Offset from, Offset to) {
    const radius = eraserCursorDiameterPx / 2;
    final steps = math.max(1, ((to - from).distance / radius).ceil());
    for (var i = 1; i <= steps; i++) {
      _eraseAt(Offset.lerp(from, to, i / steps)!, radius: radius);
    }
  }

  void _eraseAt(Offset at, {required double radius}) {
    final place = _reading.placeOn(at);
    if (place == null) return;
    final page = _pageAt(place.index);
    final shields = eraseShields?.call() ?? const <RRect>[];
    final inPdf = [
      for (final mark in _touched(at, _pdfMarksOn, withinPx: radius, shields: shields))
        if (_canRemove(mark)) RemovePdfMark(page, mark),
    ];
    if (inPdf.isNotEmpty) {
      _erased.addAll(inPdf);
      _reading.pdf.change(inPdf);
    }
    final inCanvas = _touched(at, canvasMarksOn, withinPx: radius, shields: shields).map((mark) => mark.id).toList();
    if (inCanvas.isEmpty) return;
    _erasedIds.addAll(inCanvas);
    _reading.redraw();
  }

  void endErasing() {
    if (_erased.isNotEmpty) _store.recordPdfChanges([..._erased]);
    _erased.clear();
    final gone = [
      for (final MapEntry(key: page, value: marks) in _canvas.entries)
        for (final mark in marks)
          if (_erasedIds.contains(mark.id)) RemovePdfMark(page, mark),
    ];
    _erasedIds.clear();
    _change(gone, inCanvas: true);
  }

  void markText(PdfTextMarkKind kind, {required int highlight}) {
    final picker = _reading.picker;
    _change([
      for (final MapEntry(key: index, value: lines) in picker.lines.entries)
        if (lines.isNotEmpty)
          AddPdfMark(_pageAt(index), PdfTextMark(
            id: PdfMark.newId(),
            color: kind == PdfTextMarkKind.highlight ? highlight : pdfLineColor.toARGB32(),
            kind: kind,
            lines: lines,
            words: picker.wordsOn(index),
          )),
    ], inCanvas: stay);
    picker.clear();
  }

  PdfNote? _noteAt(Offset at) {
    final place = _reading.placeOn(at);
    if (place == null) return null;
    PdfNote? among(Iterable<PdfMark> Function(int page) marks, {required bool inCanvas}) =>
        switch (_touched(at, marks, withinPx: 6).whereType<PdfNoteMark>().lastOrNull) {
          final mark? => PdfNote(at: (index: place.index, x: mark.at.x, y: mark.at.y), inCanvas: inCanvas, existing: mark,
              locked: _reading.pdf.contents!.readOnly),
          null => null,
        };
    return among(canvasMarksOn, inCanvas: true) ?? among(_pdfMarksOn, inCanvas: false);
  }

  void openMark(Offset at) {
    final place = _reading.placeOn(at);
    if (place == null) return;
    PdfMark? top(Iterable<PdfMark> Function(int) marks) => _touched(at, marks, withinPx: 2)
        .where((mark) => mark is PdfTextMark || mark is PdfInkMark && mark.highlighter).lastOrNull;
    final canvas = top(canvasMarksOn);
    final mark = canvas ?? top(_pdfMarksOn);
    if (mark == null) return;
    if (canvas == null && (!mark.ours || _reading.pdf.contents!.readOnly)) {
      if (mark is PdfTextMark && mark.comment.isNotEmpty) return openComment(place.index, mark, inCanvas: false);
      if (!_canRemove(mark)) return;
    }
    _edit = (index: place.index, mark: mark, inCanvas: canvas != null, comment: false);
    _reading.onPick();
    _reading.redraw();
  }

  void editComment() => openComment(_edit!.index, _edit!.mark as PdfTextMark, inCanvas: _edit!.inCanvas);

  void openComment(int index, PdfTextMark mark, {required bool inCanvas}) {
    _reading.picker.clear();
    keepNote();
    typedComment = mark.comment;
    _edit = (index: index, mark: mark, inCanvas: inCanvas, comment: true);
    _reading.onPick();
    _reading.redraw();
  }

  void dismiss() {
    if (_edit == null) return;
    if (commenting) return keepNote();
    _clearEdit();
  }

  void closePopups() {
    keepNote();
    dismiss();
  }

  void _clearEdit() {
    _edit = null;
    _reading.redraw();
  }

  void changeMark(PdfTextMarkKind kind, int color) {
    final old = edit;
    if (old == null) return;
    final ink = kind == PdfTextMarkKind.highlight ? color : pdfLineColor.toARGB32();
    if (old.color == ink && (old is! PdfTextMark || old.kind == kind)) return dismiss();
    replaceMark(switch (old) {
      PdfTextMark() => PdfTextMark(id: old.id, color: ink, kind: kind, lines: old.lines, words: old.words, comment: old.comment),
      PdfInkMark() => PdfInkMark(id: old.id, color: ink, width: old.width, strokes: old.strokes, highlighter: true),
      PdfNoteMark() => throw StateError('Notes have their own editor'),
    });
  }

  void replaceMark([PdfMark? replacement]) {
    final target = _edit;
    if (target == null || commentReadOnly && (replacement != null || !canRemoveComment)) return;
    _clearEdit();
    final page = _pageAt(target.index);
    _change([
      RemovePdfMark(page, target.mark),
      if (replacement != null) AddPdfMark(page, replacement),
    ], inCanvas: target.inCanvas);
  }

  bool _same(PdfNote a, PdfNote? b) => a.inCanvas == b?.inCanvas && a.existing?.key == b?.existing?.key;

  bool pressesOpenNote(Offset at) {
    final note = _noteAt(at);
    return note != null && _same(note, _note);
  }

  bool pressNote(Offset at, int pointer) {
    final hit = _noteAt(at);
    if (hit == null) return false;
    final note = _same(hit, _note) ? _note! : hit;
    final spot = _reading.spotOf(note.at.index)!;
    final corner = Offset(spot.left + note.at.x * spot.width, spot.top + note.at.y * spot.height);
    _press = (note: note, grip: (at - corner) / spot.width, pointer: pointer);
    _reading.picker.clear();
    return true;
  }

  bool _moving(PdfMark mark, bool inCanvas) =>
      dragging && _press!.note.inCanvas == inCanvas && _press!.note.existing!.id == mark.id;

  void dragNote(Offset to) {
    final press = _press!;
    if (press.note.readOnly) return endNote(cancel: true);
    final place = _reading.placeAt(to);
    if (place == null) return;
    final spot = _reading.spotOf(place.index)!;
    final size = _reading.pdf.contents!.sizes[_pageAt(place.index)];
    double fit(double value, double extent) => value.clamp(0.0, math.max(0.0, 1 - pdfNoteSide / extent));
    _destination = (index: place.index, x: fit(place.x - press.grip.dx, size.width),
        y: fit(place.y - press.grip.dy * spot.width / spot.height, size.height));
    _reading.redraw();
  }

  PdfNoteMark _movedNote(PdfNote note, PdfAt at) {
    final old = note.existing!;
    return PdfNoteMark(id: old.id, color: old.color, at: (x: at.x, y: at.y), text: note.typed.trim());
  }

  void endNote({required bool cancel}) {
    final note = _press!.note;
    final at = _destination;
    _press = null;
    _destination = null;
    if (cancel) return _reading.redraw();
    if (at == null) return _openNote(note);
    _openNote(null);
    _reading.focus.requestFocus();
    final moved = _movedNote(note, at);
    _change([
      RemovePdfMark(_pageAt(note.at.index), note.existing!),
      if (moved.text.isNotEmpty) AddPdfMark(_pageAt(at.index), moved),
    ], inCanvas: note.inCanvas);
  }

  void _openNote(PdfNote? note) {
    _note = note;
    if (note != null) _reading.onPick();
    _reading.redraw();
  }

  void addNote() {
    final picker = _reading.picker;
    final MapEntry(key: index, value: lines) = picker.lines.entries.firstWhere((entry) => entry.value.isNotEmpty);
    final page = _pageAt(index);
    final size = _reading.pdf.contents!.sizes[page];
    final step = (pdfNoteSide + 2) / size.height;
    final x = 1 - (pdfNoteSide + 7) / size.width;
    final others = [...canvasMarksOn(page), ..._pdfMarksOn(page)].whereType<PdfNoteMark>().toList();
    var y = lines.first.top;
    while (y + 2 * step < 1 && others.any((note) => (note.at.y - y).abs() < step && (note.at.x - x).abs() < step)) {
      y += step;
    }
    picker.clear();
    _openNote(PdfNote(at: (index: index, x: x, y: y), inCanvas: stay));
  }

  void addNoteAt(PdfAt at) {
    final size = _reading.pdf.contents!.sizes[_pageAt(at.index)];
    double fit(double middle, double side) => (middle - side / 2).clamp(0.0, math.max(0.0, 1 - side));
    _openNote(PdfNote(
      at: (index: at.index, x: fit(at.x, pdfNoteSide / size.width), y: fit(at.y, pdfNoteSide / size.height)),
      inCanvas: stay,
    ));
  }

  void keepNote() {
    if (commenting) return closeNote(typedComment);
    if (_note case final note?) closeNote(note.typed);
  }

  void closeNote(String typed) {
    if (commenting) {
      final mark = edit as PdfTextMark;
      final comment = typed.trim();
      _reading.focus.requestFocus();
      if (commentReadOnly || typed == mark.comment || comment == mark.comment) return _clearEdit();
      return replaceMark(PdfTextMark(id: mark.id, color: mark.color, kind: mark.kind, lines: mark.lines,
          words: mark.words, comment: comment));
    }
    final note = _note;
    if (note == null) return;
    _openNote(null);
    _reading.focus.requestFocus();
    final text = typed.trim();
    final old = note.existing;
    if (note.readOnly || text == (old?.text ?? '')) return;
    final page = _pageAt(note.at.index);
    _change([
      if (old != null) RemovePdfMark(page, old),
      if (text.isNotEmpty)
        AddPdfMark(page, PdfNoteMark(
          id: old?.id ?? PdfMark.newId(),
          color: old?.color ?? pdfNoteColor.toARGB32(),
          at: (x: note.at.x, y: note.at.y),
          text: text,
        )),
    ], inCanvas: note.inCanvas);
  }

  List<({int page, PdfMark mark, bool inCanvas})> allMarks() {
    final sizes = _reading.pdf.contents!.sizes;
    return [
      for (final page in _reading.scroll!.layout.pages)
        ...[
          for (final mark in _pdfMarksOn(page)) (page: page, mark: mark, inCanvas: false),
          for (final mark in canvasMarksOn(page)) (page: page, mark: mark, inCanvas: true),
        ]..sort((a, b) => a.mark.boundsOn(sizes[page]).top.compareTo(b.mark.boundsOn(sizes[page]).top)),
    ];
  }
}
