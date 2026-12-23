import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/render/embed_images.dart';
import '../src/rust/api.dart' show FloatingEmbedOut, FloatingState, PdfEmbedOut;
import '../theme/brand.dart';
import 'open_pdf.dart';
import 'pdf_mark_painter.dart';
import 'pdf_marking.dart';
import 'pdf_pages_view.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';
import 'pdf_window.dart';

class PdfWindows {
  PdfWindows({required this.engine, required this.controller, required this.images, required this.folder,
      required this.press, required this.cursor, required this.pen, required this.saveFailed}) {
    images.drawPdf = _picture;
  }

  final RustEngine engine;
  final CanvasController controller;
  final EmbedImages images;
  final String? Function() folder;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor Function() cursor;
  final PdfPen Function() pen;
  final void Function(OpenPdf pdf, Object error) saveFailed;

  late final _shelf = PdfShelf(saveFailed: saveFailed);
  final _windows = <int, ({PdfReading reading, Widget window})>{};

  PdfReading? readingOf(int id) => _windows[id]?.reading;

  String _pathOf(PdfEmbedOut pdf) => switch (folder()) {
    _ when pdf.original => pdf.link,
    final folder? => '$folder/${pdf.link}',
    null => '',
  };

  static List<PdfPages> _partsOf(PdfEmbedOut pdf) => [for (final (first, count) in pdf.pages) (first: first, count: count)];

  static PdfPlace _placeOf(PdfEmbedOut pdf) => (page: pdf.page, down: pdf.down, across: pdf.across, zoom: pdf.zoom);

  Widget window(int id) => (_windows[id] ??= _start(id)).window;

  ({PdfReading reading, Widget window}) _start(int id) {
    final embed = engine.pdfEmbed(id)!;
    late final PdfReading reading;
    reading = PdfReading(
      pdf: _shelf.take(_pathOf(embed)),
      parts: _partsOf(embed),
      place: _placeOf(embed),
      onSettled: (place) {
        if (controller.setPdfView(id, place)) images.forgetPdf(id);
      },
      onPick: () => _pickIn(reading),
      marks: _MarkStore(this, id, _pathOf(embed)),
    );
    return (reading: reading, window: PdfWindow(key: ValueKey('pdf-window-$id'), reading: reading, press: press, cursor: cursor, pen: pen));
  }

  PdfReading? _picked;

  PdfReading? get picked => switch (_picked) {
    final reading? when !reading.picker.isEmpty || reading.marking.note != null => reading,
    _ => null,
  };

  void _pickIn(PdfReading reading) {
    if (_picked != reading) _picked?.picker.clear();
    _picked = reading;
  }

  bool unpick() {
    if (_picked case final reading? when !reading.picker.isEmpty) {
      reading.picker.clear();
      return true;
    }
    return false;
  }

  final _steps = <int, ({String path, List<PdfChange> changes})>{};

  void _record(String path, List<PdfChange> changes) {
    _steps[controller.recordOutsideChange()] = (path: path, changes: changes);
    _forgetPictures(path);
  }

  void _forgetPictures(String path) {
    for (final item in engine.listEmbeds()) {
      if (item.pdf && _pathOf(engine.pdfEmbed(item.id)!) == path) images.forgetPdf(item.id);
    }
  }

  void followHistory() {
    for (final (:step, :redone) in _steps.isEmpty ? const <({int step, bool redone})>[] : controller.takeOutsideSteps()) {
      if (_steps[step] case (:final path, :final changes)) {
        unawaited(_replay(path, redone ? changes : undoneChanges(changes)));
      }
    }
    for (final MapEntry(key: id, value: (:reading, window: _)) in _windows.entries) {
      if (engine.pdfEmbed(id) != null) reading.marking.reread();
    }
    for (final item in engine.listEmbeds()) {
      if (item.pdf) images.forgetPdf(item.id);
    }
  }

  Future<void> _replay(String path, List<PdfChange> changes) async {
    final pdf = _shelf.take(path);
    try {
      await pdf.ready;
      if (pdf.contents == null) return;
      pdf.change(changes);
      _forgetPictures(path);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  void follow(List<FloatingEmbedOut> embeds) {
    if (_windows.isEmpty) return;
    final open = {for (final e in embeds) if (e.pdf && e.state == FloatingState.open) e.id};
    final gone = [for (final id in _windows.keys) if (!open.contains(id)) id];
    if (gone.isEmpty) return;
    final readings = [for (final id in gone) _windows.remove(id)!.reading];
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
  }

  void _finish(PdfReading reading) {
    if (_picked == reading) _picked = null;
    reading.dispose();
    _shelf.giveBack(reading.pdf);
  }

  Future<void> save() => _shelf.save();

  void settle() {
    for (final (:reading, window: _) in _windows.values) {
      reading.settleNow();
    }
  }

  Future<ui.Image?> _picture(int id, int side) async {
    final embed = engine.pdfEmbed(id);
    if (embed == null) return null;
    final pdf = _shelf.take(_pathOf(embed));
    try {
      await pdf.ready;
      final contents = pdf.contents;
      if (contents == null) return null;
      final scroll = PdfScroll(pdfLayoutOf(_partsOf(embed), contents.sizes), readingOf(id)?.place ?? _placeOf(embed),
          width: embed.width, height: embed.height);
      return await _draw(pdf, scroll, side / math.max(embed.width, embed.height), engine.pdfMarks(id));
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  Future<ui.Image> _draw(OpenPdf pdf, PdfScroll scroll, double scale, List<PdfChange> marks) async {
    final recorder = ui.PictureRecorder();
    final area = Rect.fromLTWH(0, 0, scroll.width * scale, scroll.height * scale);
    final width = math.max(1, area.width.round());
    final height = math.max(1, area.height.round());
    final canvas = Canvas(recorder)..drawRect(area, Paint()..color = BrandTokens.light.desk);
    final drawn = <ui.Image>[];
    for (final spot in scroll.visible) {
      final page = scroll.layout.pages[spot.index];
      final pageWidth = math.max(1, (spot.width * scale).round());
      final at = Offset((spot.left * scale).roundToDouble(), (spot.top * scale).roundToDouble());
      final sheet = at & Size(pageWidth.toDouble(), pdf.rasters!.heightOf(page, pageWidth).toDouble());
      paintPdfPaper(canvas, sheet);
      final shown = sheet.intersect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));
      if (shown.width < 1 || shown.height < 1) continue;
      final part = (
        page: page,
        pageWidth: pageWidth,
        pageHeight: sheet.height.toInt(),
        left: (shown.left - at.dx).toInt(),
        top: (shown.top - at.dy).toInt(),
        width: shown.width.toInt(),
        height: shown.height.toInt(),
      );
      final image = await pdfAreaImage(await renderPdf(pdf.path, part), part);
      canvas.drawImage(image, shown.topLeft, Paint());
      drawn.add(image);
      canvas
        ..save()
        ..clipRect(sheet);
      for (final PdfChange(page: marked, :mark) in marks) {
        if (marked == page) paintPdfMark(canvas, mark, sheet, pdf.contents!.sizes[page]);
      }
      canvas.restore();
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    for (final part in drawn) {
      part.dispose();
    }
    return image;
  }

  void dispose() {
    images.drawPdf = null;
    for (final (:reading, window: _) in _windows.values) {
      _finish(reading);
    }
    _windows.clear();
    _shelf.dispose();
  }
}

class _MarkStore implements PdfMarkStore {
  _MarkStore(this._windows, this._id, this._path);

  final PdfWindows _windows;
  final int _id;
  final String _path;

  @override
  List<PdfChange> canvasMarks() => _windows.engine.pdfMarks(_id);

  @override
  bool changeCanvasMarks(List<PdfChange> changes) {
    final changed = _windows.controller.changePdfMarks(
      _id,
      remove: [for (final change in changes.whereType<RemovePdfMark>()) int.parse(change.mark.id)],
      add: changes.whereType<AddPdfMark>().toList(),
    );
    if (changed) _windows.images.forgetPdf(_id);
    return changed;
  }

  @override
  void recordPdfChanges(List<PdfChange> changes) => _windows._record(_path, changes);

  @override
  bool get marksStay => _windows.engine.pdfEmbed(_id)?.marksStay ?? false;

  @override
  set marksStay(bool stay) => _windows.controller.keepPdfMarksInCanvas(_id, stay: stay);
}
