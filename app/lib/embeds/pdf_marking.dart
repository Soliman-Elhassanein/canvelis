import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_selection.dart';
import '../theme/brand.dart';
import 'pdf_reading.dart';

typedef PdfPen = ({int color, double width, bool highlighter});

class PdfNote {
  PdfNote({required this.at, required this.inCanvas, this.existing});

  final PdfAt at;
  final bool inCanvas;
  final PdfNoteMark? existing;
  late String typed = existing?.text ?? '';

  bool get readOnly => existing != null && !inCanvas && !existing!.ours;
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

  late Map<int, List<PdfMark>> _canvas = _byPage();
  ({int index, PdfPen pen, double scale, List<PdfPoint> points})? _stroke;
  final _erased = <PdfChange>[];
  final _erasedIds = <String>{};
  PdfNote? _note;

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
    _canvas = _byPage();
    _reading.redraw();
  }

  Iterable<PdfMark> canvasMarksOn(int page) =>
      (_canvas[page] ?? const <PdfMark>[]).where((mark) => !_erasedIds.contains(mark.id));

  Iterable<PdfMark> drawnOver(int page) => [
    ...canvasMarksOn(page),
    for (final fresh in _reading.pdf.undrawn)
      if (fresh.page == page) fresh.mark,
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

  Iterable<PdfMark> _touched(Offset at, Iterable<PdfMark> Function(int page) marks, {required double withinPx}) {
    final place = _reading.placeOn(at);
    if (place == null) return const [];
    final page = _pageAt(place.index);
    final size = _reading.pdf.contents!.sizes[page];
    final within = withinPx * size.width / _reading.spotOf(place.index)!.width;
    return marks(page).where((mark) => touchesPdfMark(mark, size, (x: place.x, y: place.y), within: within));
  }

  Iterable<PdfMark> _pdfMarksOn(int page) => _reading.pdf.marks[page] ?? const [];

  void eraseAt(Offset at, {required double radius}) {
    final place = _reading.placeOn(at);
    if (place == null) return;
    final page = _pageAt(place.index);
    final inPdf = [
      for (final mark in _touched(at, _pdfMarksOn, withinPx: radius))
        if (mark.ours) RemovePdfMark(page, mark),
    ];
    if (inPdf.isNotEmpty) {
      _erased.addAll(inPdf);
      _reading.pdf.change(inPdf);
    }
    final inCanvas = _touched(at, canvasMarksOn, withinPx: radius).map((mark) => mark.id).toList();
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
          final mark? => PdfNote(at: (index: place.index, x: mark.at.x, y: mark.at.y), inCanvas: inCanvas, existing: mark),
          null => null,
        };
    return among(canvasMarksOn, inCanvas: true) ?? among(_pdfMarksOn, inCanvas: false);
  }

  bool hasNoteAt(Offset at) => _noteAt(at) != null;

  bool openNoteAt(Offset at) {
    final note = _noteAt(at);
    if (note != null) _openNote(note);
    return note != null;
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
    if (_note case final note?) closeNote(note.typed);
  }

  void closeNote(String typed) {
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
