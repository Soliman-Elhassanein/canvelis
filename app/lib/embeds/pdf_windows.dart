import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/speech.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/render/embed_images.dart';
import '../src/rust/api.dart' show FloatingEmbedOut, FloatingState, PdfEmbedOut;
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_title.dart';
import 'open_pdf.dart';
import 'pdf_mark_painter.dart';
import 'pdf_marking.dart';
import 'pdf_pages_view.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';
import 'pdf_speaker.dart';
import 'pdf_window.dart';

class PdfWindows {
  PdfWindows({required this.engine, required this.controller, required this.images, required this.folder, required this.refresh,
      required this.press, required this.cursor, required this.pen, required this.saveFailed,
      required this.find, required this.cannotSpeak}) {
    images.drawPdf = _picture;
  }

  final RustEngine engine;
  final CanvasController controller;
  final EmbedImages images;
  final String? Function() folder;
  final VoidCallback refresh;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor Function() cursor;
  final PdfPen Function() pen;
  final void Function(OpenPdf pdf, Object error) saveFailed;
  final void Function(int id, String path) find;

  final VoidCallback cannotSpeak;
  late final PdfSpeaker? speaker = Speech.available ? PdfSpeaker(refused: cannotSpeak) : null;

  late final _shelf = PdfShelf(saveFailed: saveFailed, opened: _opened);
  final _windows = <int, PdfReading>{};
  final _built = <int, PdfWindow>{};

  PdfReading? readingOf(int id) => _windows[id];

  String _pathOf(PdfEmbedOut pdf) => switch (folder()) {
    _ when pdf.original => pdf.link,
    final folder? => '$folder/${pdf.link}',
    null => '',
  };

  static List<PdfPages> _partsOf(PdfEmbedOut pdf) => [for (final (first, count) in pdf.pages) (first: first, count: count)];

  static PdfPlace _placeOf(PdfEmbedOut pdf) => (page: pdf.page, down: pdf.down, across: pdf.across, zoom: pdf.zoom);

  Widget window(int id, EmbedTitle title) {
    final reading = _windows[id] ??= _start(id);
    final built = _built[id];
    if (built != null && built.reading == reading && built.title.name == title.name) return built;
    return _built[id] = PdfWindow(reading: reading, title: title, pages: _pagesOf(id, reading));
  }

  PdfReading _start(int id) {
    final embed = engine.pdfEmbed(id)!;
    late final PdfReading reading;
    return reading = PdfReading(
      pdf: _shelf.take(_pathOf(embed)),
      parts: _partsOf(embed),
      place: _placeOf(embed),
      onSettled: (place) {
        if (controller.setPdfView(id, place)) redrawLater(id);
      },
      onPick: () => _pickIn(reading),
      marks: _MarkStore(this, id, _pathOf(embed)),
    );
  }

  VoidCallback _findOf(int id) => () => find(id, _pathOf(engine.pdfEmbed(id)!));

  Widget page(int id) => _pagesOf(id, _windows[id] ??= _start(id));

  PdfPagesArea _pagesOf(int id, PdfReading reading) =>
      PdfPagesArea(key: ObjectKey(reading), reading: reading, press: press, cursor: cursor, pen: pen, speaker: speaker, onFind: _findOf(id));

  Widget bar(int id, EmbedTitle title, PinnedUse pinned) => pinned.on
      ? PdfBar(reading: _windows[id] ??= _start(id), title: title, pinned: pinned)
      : PdfRestingBar(title: title, page: _pictured[id] ?? engine.pdfEmbed(id)!.page, pinned: pinned, reading: () => readingOf(id));

  final _pictured = <int, int>{};

  final _used = <int>{};
  final _outdated = <int>{};
  final _leaving = <int>{};
  int? _focused;
  bool _disposed = false;

  int? get focused => _focused;

  bool inUse(int id) => _used.contains(id);

  void redrawLater(int id) {
    if (inUse(id)) {
      _outdated.add(id);
    } else {
      images.forgetPdf(id);
    }
  }

  void use(int id) {
    if (_disposed || engine.pdfEmbed(id) == null) return;
    _used.add(id);
    if (_focused != id) controller.clearSelection();
    _focused = id;
    (_windows[id] ??= _start(id)).focus.requestFocus();
    refresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_focused == id) _windows[id]?.focus.requestFocus();
    });
  }

  void release() {
    final focus = _windows[_focused]?.focus;
    if (_focused == null) return;
    _focused = null;
    if (focus != null && focus.hasFocus) focus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    refresh();
  }

  Future<void> leave(int id) async {
    if (!inUse(id) || !_leaving.add(id)) return;
    readingOf(id)
      ?..marking.keepNote()
      ..settleNow();
    if (_outdated.remove(id)) {
      images.forgetPdf(id);
      for (var frames = 0; frames < _pictureFrames && !_disposed && !images.has(~id) && !images.failed(~id); frames++) {
        refresh();
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    _leaving.remove(id);
    if (_disposed || !inUse(id)) return;
    if (_focused == id) release();
    _rest(id);
    refresh();
  }

  void _rest(int id) {
    _used.remove(id);
    if (_focused == id) _focused = null;
    if (_outdated.remove(id)) images.forgetPdf(id);
  }

  void keepNotes() {
    for (final reading in _windows.values.toList()) {
      reading.marking.keepNote();
    }
  }

  static const _pictureFrames = 60;

  PdfReading? _picked;

  Iterable<int> get _away => _used.where((id) => id != _focused);

  Iterable<PdfReading> get _pickedAway => [for (final id in _away) ?_windows[id]];

  static bool _hasPick(PdfReading reading) => !reading.picker.isEmpty || reading.marking.note != null;

  PdfReading? get picked => switch (_picked) {
    final reading? when _hasPick(reading) && !_pickedAway.contains(reading) => reading,
    _ => null,
  };

  Iterable<PdfReading> get popups => {?picked, ..._pickedAway.where(_hasPick)};

  int? pinnedAs(PdfReading reading) => _used.where((id) => _windows[id] == reading).firstOrNull;

  void _pickIn(PdfReading reading) {
    if (_picked case final last? when last != reading && pinnedAs(last) == null) last.picker.clear();
    _picked = reading;
  }

  bool unpick() {
    if (picked case final reading? when !reading.picker.isEmpty) {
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

  void _forgetPictures(String path) => _embedsAt(path).forEach(redrawLater);

  List<int> _embedsAt(String path) => [
    for (final item in engine.listEmbeds())
      if (item.pdf && _pathOf(engine.pdfEmbed(item.id)!) == path) item.id,
  ];

  int pagesNeededAt(String path) => [
    for (final id in _embedsAt(path))
      for (final (first, count) in engine.pdfEmbed(id)!.pages) first + count,
  ].fold(0, math.max);

  final _waiting = <String, List<PdfChange>>{};

  void keepForLater(String path, List<PdfChange> changes) {
    if (changes.isNotEmpty) (_waiting[path] ??= []).addAll(changes);
  }

  void _opened(OpenPdf pdf) {
    if (_waiting.remove(pdf.path) case final changes?) pdf.change(changes);
  }

  void restart(String path, {List<PdfChange> keep = const []}) {
    final readings = [
      for (final id in _windows.keys.toList())
        if (_windows[id]!.pdf.path == path) _windows.remove(id)!,
    ];
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
    _shelf.forget(path);
    _forgetPictures(path);
    keepForLater(path, keep);
    if (_waiting.containsKey(path)) {
      final pdf = _shelf.take(path);
      unawaited(pdf.ready.whenComplete(() => _shelf.giveBack(pdf)));
    }
    refresh();
  }

  void relink(String path, {required String link, required bool original, List<PdfChange> keep = const []}) {
    for (final id in _embedsAt(path)) {
      controller.relinkPdf(id, link: link, original: original);
    }
    final next = original ? link : '${folder()}/$link';
    _steps.updateAll((_, step) => step.path == path ? (path: next, changes: step.changes) : step);
    _shelf.moved(path, next);
    final waiting = [...?_waiting.remove(path), ...keep];
    restart(path);
    restart(next, keep: waiting);
  }

  void drop(String path, List<PdfChange> changes) {
    final ids = {for (final change in changes) change.mark.id};
    _steps.removeWhere((_, step) => step.path == path && step.changes.any((change) => ids.contains(change.mark.id)));
    restart(path);
  }

  void keepInCanvas(String path, List<PdfChange> changes) {
    final left = changes.whereType<AddPdfMark>().toList();
    for (final id in _embedsAt(path)) {
      final parts = _partsOf(engine.pdfEmbed(id)!);
      bool shown(AddPdfMark add) => parts.any((part) => add.page >= part.first && add.page < part.first + part.count);
      final here = left.where(shown).toList();
      left.removeWhere(shown);
      if (here.isNotEmpty) controller.changePdfMarks(id, remove: const [], add: here);
      controller.keepPdfMarksInCanvas(id, stay: true);
    }
    drop(path, changes);
  }

  void followHistory() {
    for (final (:step, :redone) in _steps.isEmpty ? const <({int step, bool redone})>[] : controller.takeOutsideSteps()) {
      if (_steps[step] case (:final path, :final changes)) {
        unawaited(_replay(path, redone ? changes : undoneChanges(changes)));
      }
    }
    for (final MapEntry(key: id, value: reading) in _windows.entries) {
      if (engine.pdfEmbed(id) != null) reading.marking.reread();
    }
    for (final item in engine.listEmbeds()) {
      if (item.pdf) redrawLater(item.id);
    }
  }

  Future<void> _replay(String path, List<PdfChange> changes) async {
    final pdf = _shelf.take(path);
    try {
      await pdf.ready;
      if (pdf.contents == null) {
        _waiting[path]?.addAll(changes);
        return;
      }
      pdf.change(changes);
      _forgetPictures(path);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  void follow(List<FloatingEmbedOut> embeds) {
    for (final id in _used.toList()) {
      if (embeds.any((e) => e.id == id) || engine.pdfEmbed(id) == null) _rest(id);
    }
    _built.removeWhere((id, _) => !_windows.containsKey(id));
    if (_windows.isEmpty) return;
    final open = {for (final e in embeds) if (e.pdf && e.state == FloatingState.open) e.id, ..._used};
    final gone = [for (final id in _windows.keys) if (!open.contains(id)) id];
    if (gone.isEmpty) return;
    final readings = [for (final id in gone) _windows.remove(id)!];
    if (readings.contains(_picked)) _picked = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
  }

  void _finish(PdfReading reading) {
    if (_picked == reading) _picked = null;
    speaker?.leave(reading);
    reading.dispose();
    _shelf.giveBack(reading.pdf);
  }

  Future<void> save() => _shelf.save();

  bool get unsaved => _waiting.isNotEmpty || _shelf.unsaved;

  void askAgain() => _shelf.askAgain();

  void remember(String path, String? password) => _shelf.remember(path, password);

  void settle() {
    for (final reading in _windows.values) {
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
      _pictured[id] = scroll.currentPage;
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
    _disposed = true;
    images.drawPdf = null;
    for (final reading in _windows.values) {
      _finish(reading);
    }
    _windows.clear();
    speaker?.dispose();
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
    if (changed) _windows.redrawLater(_id);
    return changed;
  }

  @override
  void recordPdfChanges(List<PdfChange> changes) => _windows._record(_path, changes);

  @override
  bool get marksStay => _windows.engine.pdfEmbed(_id)?.marksStay ?? false;
}
