import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/speech.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/frame_owner.dart';
import '../extensions/extension_host.dart';
import '../pdf_links.dart';
import '../settings.dart' show PdfTool;
import '../src/rust/api.dart' show FloatingEmbedOut, FloatingState, PdfEmbedOut;
import '../theme/brand.dart';
import 'embed_title.dart';
import 'open_pdf.dart';
import 'pdf_column_ink.dart';
import 'pdf_mark_painter.dart';
import 'pdf_pages_view.dart';
import 'pdf_rasters.dart';
import 'pdf_reading.dart';
import 'pdf_speaker.dart';
import 'pdf_tool_button.dart' show PdfToolChoice;
import 'pdf_window.dart';

class PdfWindows {
  PdfWindows({required this.engine, required this.controller, required this.images, required this.folder, PdfLinks? links, required this.frames,
      required this.press, required this.cursor, required this.pen, required this.tool, required this.chooseTool, required this.saveFailed,
      required this.find, required this.cannotSpeak}) : links = links ?? PdfLinks(null, null) {
    images.drawPdf = _picture;
    images.paintPdfOverflow = _paintOverflow;
    images.paintColumn = _paintColumn;
  }

  final RustEngine engine;
  final CanvasController controller;
  final EmbedImages images;
  final String? Function() folder;
  final PdfLinks links;
  final FrameOwner frames;
  final PdfPress Function(int id, PointerDownEvent event) press;
  final MouseCursor Function(int id) cursor;
  final PdfPen Function(int id) pen;
  final PdfTool Function(int id) tool;
  final void Function(int id, PdfTool tool) chooseTool;
  final void Function(OpenPdf pdf, Object error) saveFailed;
  final void Function(int id, String path) find;

  late final ValueChanged<int> search;
  void Function(Rect page, Rect? line)? jumpColumn;
  List<RRect> Function(int id, PdfReading reading)? eraseShields;
  Rect? Function(int id, PdfReading reading)? sheetClip;
  int? lastTouched;
  final VoidCallback cannotSpeak;
  late final PdfSpeaker? speaker = Speech.available ? PdfSpeaker(refused: cannotSpeak) : null;

  late final _shelf = PdfShelf(frames.work, memory: images.memory, links: links, saveFailed: saveFailed, opened: _opened);
  final _windows = <int, PdfReading>{};
  final _built = <int, PdfWindow>{};
  PdfReading? _selectionReading;

  int? idOf(PdfReading reading) => _windows.keys.where((id) => _windows[id] == reading).firstOrNull;

  PdfReading? readingOf(int id) => _windows[id];

  void _selectionChanged(int id, PdfReading reading, Map<String, dynamic>? selection) {
    if (_disposed || _windows[id] != reading) return;
    if (selection == null) {
      if (_selectionReading != reading) return;
      _selectionReading = null;
      ExtensionHost.instance.setSurfaceSelection('pdf', null);
      return;
    }
    _selectionReading = reading;
    ExtensionHost.instance.setSurfaceSelection('pdf', selection);
  }

  void _clearSelection([PdfReading? reading]) {
    if (reading != null && _selectionReading != reading) return;
    if (_selectionReading == null) return;
    _selectionReading = null;
    ExtensionHost.instance.setSurfaceSelection('pdf', null);
  }

  /// Returns the source file path and page sizes of a PDF embed.
  ///
  /// The callback runs while the PDF is held open so immediate rendering can
  /// use the same document without racing the shelf's idle close. Returns null
  /// when the embed does not exist or its file cannot be opened.
  Future<T?> withSource<T>(int id, Future<T> Function(String path, List<PdfPageSize> sizes) action) async {
    if (_disposed) return null;
    final embed = engine.pdfEmbed(id);
    if (embed == null) return null;
    final path = _pathOf(embed);
    if (PdfLinks.blocked(path)) return null;
    final pdf = _shelf.take(path);
    try {
      await pdf.ready;
      if (_disposed) return null;
      final contents = pdf.contents;
      if (contents == null || pdf.closed) return null;
      return await action(path, contents.sizes);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  bool tracksColumn(int id) {
    final reading = _windows[id];
    return reading != null && reading.column &&
        (id == lastTouched || reading.finder != null || reading.marking.note != null || reading.marking.commenting || speaker?.speaksIn(reading) == true);
  }

  String _pathOf(PdfEmbedOut pdf) => switch (folder()) {
    _ when pdf.original => links.readerKey(pdf.link),
    final folder? => '$folder/${pdf.link}',
    null => PdfLinks.missingCopy(pdf.link),
  };

  static List<PdfPages> _partsOf(PdfEmbedOut pdf) => [for (final (first, count) in pdf.pages) (first: first, count: count)];

  static PdfPlace _placeOf(PdfEmbedOut pdf) => (page: pdf.page, down: pdf.down, across: pdf.across, zoom: pdf.zoom);

  Widget window(int id, EmbedTitle title) {
    final reading = _windows[id] ??= _start(id);
    final built = _built[id];
    if (built != null && built.reading == reading && built.title.name == title.name &&
        built.tool.tool == tool(id) && built.pages.cursor == cursor(id)) {
      return built;
    }
    return _built[id] = PdfWindow(reading: reading, title: title, tool: toolOf(id), pages: _pagesOf(id, reading));
  }

  PdfToolChoice toolOf(int id) => (tool: tool(id), choose: (tool) => chooseTool(id, tool));

  PdfReading _start(int id) {
    final embed = engine.pdfEmbed(id)!;
    late final PdfReading reading;
    var picked = false;
    var panel = false;
    return reading = PdfReading(
      pdf: _shelf.take(_pathOf(embed)),
      parts: _partsOf(embed),
      place: _placeOf(embed),
      embedId: id,
      onSelectionChanged: (selection) => _selectionChanged(id, reading, selection),
      onSettled: (place) {
        if (controller.setPdfView(id, place)) redrawLater(id);
      },
      find: () => search(id),
      onPick: () => _pickIn(reading),
      marks: _MarkStore(this, id, _pathOf(embed)),
    )..jumpColumn = jumpColumn
    ..sheetClip = (() => sheetClip?.call(id, reading))
    ..marking.eraseShields = (() => eraseShields?.call(id, reading) ?? const [])
    ..chrome.addListener(() {
      if (panel == reading.panelOpen) return;
      panel = reading.panelOpen;
      if (panel && _pinned.contains(id)) _used.add(id);
      if (reading.column || _pinned.contains(id)) frames.changed(FrameReason.tools);
    })
    ..addListener(() {
      if (reading.column || reading.overflow) images.pdfPageChanged();
      final now = _hasPick(reading);
      if (now == picked) return;
      picked = now;
      frames.changed(FrameReason.pdfPage);
    });
  }

  VoidCallback _findOf(int id) => () => find(id, _pathOf(engine.pdfEmbed(id)!));

  Widget page(int id, {double zoom = 1, bool overflow = false}) {
    final reading = pinnedReading(id)..overflow = overflow;
    return _pagesOf(id, reading, zoom: zoom);
  }

  PdfPagesArea _pagesOf(int id, PdfReading reading, {double zoom = 1}) =>
      PdfPagesArea(key: ObjectKey(reading), panelZoom: zoom, reading: reading, press: (event) => press(id, event), cursor: cursor(id),
          pen: () => pen(id), speaker: speaker, onFind: _findOf(id));

  PdfReading pinnedReading(int id) => _windows[id] ??= _start(id);

  Future<PdfLayout?> layoutFor(int id) async {
    final known = readingOf(id)?.scroll?.layout;
    if (known != null) return known;
    final embed = engine.pdfEmbed(id);
    if (embed == null) return null;
    final pdf = _shelf.take(_pathOf(embed));
    try {
      await pdf.ready;
      final contents = pdf.contents;
      return contents == null ? null : pdfLayoutOf(_partsOf(embed), contents.sizes);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  void lengthChanged(int id) {
    _rest(id);
    images.forgetPdf(id);
    lastTouched = id;
  }

  Set<int> _pinned = const {};
  final _used = <int>{};
  final _outdated = <int>{};
  int? _focused;
  bool _disposed = false;

  int? get focused => _focused;

  bool inUse(int id) => _used.contains(id);

  bool scrolls(int id) => readingOf(id)?.pdf.trouble == null;

  final _looks = <int, List<Object?>>{};
  final _fileChanges = <(String, int?), int>{};

  List<Object?>? _lookOf(int id) {
    final embed = engine.pdfEmbed(id);
    if (embed == null) return null;
    final (path, parts) = (_pathOf(embed), _partsOf(embed));
    bool shows(int page) => parts.any((part) => page >= part.first && page < part.first + part.count);
    return [
      path, embed.width, embed.height, _placeOf(embed), ...parts,
      for (final MapEntry(key: (changed, page), value: times) in _fileChanges.entries)
        if (changed == path && (page == null || shows(page))) (page, times),
      for (final PdfChange(:page, :mark) in engine.pdfMarks(id)) ...[
        (page, mark.color),
        ...switch (mark) {
          PdfTextMark(:final kind, :final lines, :final comment) => [kind, comment, ...lines],
          PdfInkMark(:final width, :final highlighter, :final strokes) =>
            [width, highlighter, for (final stroke in strokes) ...[stroke.length, ...stroke]],
          PdfNoteMark(:final at) => [at],
        },
      ],
    ];
  }

  void redrawLater(int id) {
    if (listEquals(_looks[id], _lookOf(id))) return;
    if (inUse(id)) {
      _outdated.add(id);
    } else {
      images.forgetPdf(id);
    }
  }

  void use(int id) {
    if (_disposed || engine.pdfEmbed(id)?.fullLength != false) return;
    _used.add(id);
    if (_focused != id) controller.clearSelection();
    lastTouched = id;
    _focused = id;
    (_windows[id] ??= _start(id)).focus.requestFocus();
    frames.changed(FrameReason.pdfPage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_focused == id) _windows[id]?.focus.requestFocus();
    });
  }

  void release() {
    final focus = _windows[_focused]?.focus;
    if (_focused == null) return;
    _focused = null;
    if (focus != null && focus.hasFocus) focus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    frames.changed(FrameReason.pdfPage);
  }

  void _rest(int id) {
    _used.remove(id);
    if (_focused == id) _focused = null;
    if (_outdated.remove(id)) WidgetsBinding.instance.addPostFrameCallback((_) => images.forgetPdf(id));
  }

  bool get hasPopups => _windows.values.any(_hasPick);

  void keepNotes() {
    for (final reading in _windows.values.toList()) {
      reading.marking.keepNote();
    }
  }

  void closePopups() {
    for (final reading in _windows.values.toList()) {
      reading.closePopups();
    }
  }

  void closePanels() {
    for (final reading in _windows.values.toList()) {
      reading.panelOpen = false;
    }
  }

  void leaveAll() {
    final used = _used.toList();
    release();
    for (final id in used) {
      readingOf(id)
        ?..marking.keepNote()
        ..settleNow();
      _rest(id);
    }
    if (used.isNotEmpty) frames.changed(FrameReason.pdfPage);
  }

  PdfReading? _picked;

  Iterable<int> get _away => _used.where((id) => id != _focused);

  Iterable<PdfReading> get _pickedAway => [for (final id in _away) ?_windows[id]];

  static bool _hasPick(PdfReading reading) => !reading.picker.isEmpty || reading.marking.note != null || reading.marking.edit != null;

  PdfReading? get picked => switch (_picked) {
    final reading? when _hasPick(reading) && !_pickedAway.contains(reading) => reading,
    _ => null,
  };

  Iterable<PdfReading> get popups => {?picked, ..._pickedAway.where(_hasPick)};

  int? pinnedAs(PdfReading reading) {
    final id = idOf(reading);
    return _pinned.contains(id) || _used.contains(id) ? id : null;
  }

  void _pickIn(PdfReading reading) {
    if (_picked case final last? when last != reading && pinnedAs(last) == null) last.picker.clear();
    _picked = reading;
  }

  bool unpick() {
    if (picked case final reading? when reading.marking.edit != null) {
      reading.marking.dismiss();
      return true;
    }
    if (picked case final reading? when !reading.picker.isEmpty) {
      reading.picker.clear();
      return true;
    }
    return false;
  }

  final _steps = <int, ({String path, List<PdfChange> changes})>{};

  void finishErase(PdfColumnInk ink) {
    final removed = ink.removed.toList();
    final changes = ink.erased.values.toList();
    final step = engine.finishPdfErase(ink.id, removed, outside: changes.isNotEmpty);
    if (removed.isNotEmpty) {
      ink.reading.marking.reread();
      redrawLater(ink.id);
    }
    if (step != null) {
      ink.reading.pdf.change(changes);
      _record(ink.reading.pdf.path, changes, step: step);
    }
  }

  void _record(String path, List<PdfChange> changes, {int? step}) {
    _steps[step ?? controller.recordOutsideChange()] = (path: path, changes: changes);
    _forgetPictures(path, changes);
    frames.changed(FrameReason.pdfPage);
  }

  void _forgetPictures(String path, [List<PdfChange>? changes]) {
    for (final page in changes?.map((change) => change.page).toSet() ?? {null}) {
      _fileChanges.update((path, page), (times) => times + 1, ifAbsent: () => 1);
    }
    _embedsAt(path).forEach(redrawLater);
  }

  List<int> _embedsAt(String path) => [
    for (final item in engine.listEmbeds())
      if (item.pdf && _pathOf(engine.pdfEmbed(item.id)!) == path) item.id,
  ];

  bool hasSource(String path) => _embedsAt(path).isNotEmpty;

  int pagesNeededAt(String path) => [
    for (final id in _embedsAt(path))
      for (final (first, count) in engine.pdfEmbed(id)!.pages) first + count,
  ].fold(0, math.max);

  final _waiting = <String, List<PdfChange>>{};
  final _deferred = <String, List<PdfChange>>{};

  void keepForLater(String path, List<PdfChange> changes) {
    if (changes.isNotEmpty) (_waiting[path] ??= []).addAll(changes);
  }

  void _opened(OpenPdf pdf) {
    final changes = [...?_waiting.remove(pdf.path), ...?_deferred.remove(pdf.path)];
    if (changes.isNotEmpty) pdf.change(changes);
  }

  int _session = 0;

  void libraryChanged({required bool sameCanvas}) {
    final readings = _windows.values.toList();
    _clearSelection();
    _windows.clear();
    _built.clear();
    _picked = null;
    final session = _session;
    if (!sameCanvas) {
      _session++;
      _waiting.clear();
      _deferred.clear();
      _steps.clear();
      _shelf.clearVersions();
    }
    _fileChanges.clear();
    _looks.clear();
    _shelf.retire((path, changes) {
      if (session == _session) keepForLater(path, changes);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
    var redraw = readings.isNotEmpty;
    for (final item in engine.listEmbeds()) {
      if (!item.pdf) continue;
      images.forgetPdf(item.id, discard: true);
      redraw = true;
    }
    if (redraw) frames.changed(FrameReason.pdfPage);
  }

  void resolveReplacement(String path, {required PdfStamp? approved, required List<PdfChange> changes}) {
    _shelf.acceptVersion(path, approved);
    if (approved == null) _steps.removeWhere((_, step) => step.path == path);
    restart(path, keep: approved == null ? const [] : changes);
  }

  void restart(String path, {List<PdfChange> keep = const []}) {
    final readings = [
      for (final id in _windows.keys.toList())
        if (_windows[id]!.pdf.path == path) _windows.remove(id)!,
    ];
    for (final reading in readings) {
      _clearSelection(reading);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
    _shelf.forget(path);
    _forgetPictures(path);
    keepForLater(path, keep);
    if (_waiting.containsKey(path)) {
      final pdf = _shelf.take(path);
      unawaited(pdf.ready.whenComplete(() => _shelf.giveBack(pdf)));
    }
    frames.changed(FrameReason.pdfPage);
  }

  void relink(String path, {required String link, required bool original, PdfStamp? copyStamp, OpenPdf? pending}) {
    final ids = _embedsAt(path);
    if (ids.isEmpty) throw StateError('No PDF to relink');
    final stored = original ? links.picked(link) : link;
    for (final id in ids) {
      if (!controller.relinkPdf(id, link: stored, original: original)) throw StateError('PDF link rejected');
    }
    final next = original ? link : '${folder()}/$link';
    _steps.updateAll((_, step) => step.path == path ? (path: next, changes: step.changes) : step);
    _shelf.moved(path, next);
    if (copyStamp != null) {
      links.guardCopy(next);
      _shelf.acceptVersion(next, copyStamp);
    }
    final waiting = [...?_waiting.remove(path), ...?_deferred.remove(path), ...?pending?.takeUnsaved()];
    restart(path);
    restart(next, keep: waiting);
  }

  void drop(String path, List<PdfChange> changes) {
    final ids = {for (final change in changes) change.mark.key};
    _steps.removeWhere((_, step) => step.path == path && step.changes.any((change) => ids.contains(change.mark.key)));
    restart(path);
  }

  void keepInCanvas(String path, List<PdfChange> changes) {
    final left = changes.whereType<AddPdfMark>().where((change) => change.mark.origin == null).toList();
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
    if (speaker?.inColumn == true) speaker!.stop();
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
    final session = _session;
    void defer() {
      if (session == _session) (_deferred[path] ??= []).addAll(changes);
    }
    if (_embedsAt(path).isEmpty) return defer();
    final pdf = _shelf.take(path);
    try {
      await pdf.ready;
      if (pdf.closed) return defer();
      if (pdf.contents == null) {
        keepForLater(path, changes);
        return;
      }
      pdf.change(changes);
      _forgetPictures(path, changes);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  bool _paintOverflow(Canvas canvas, int id, Rect rect) {
    final reading = _windows[id];
    final scroll = reading?.scroll;
    if (reading == null || reading.column || scroll == null || rect.isEmpty) return false;
    canvas
      ..save()
      ..drawRect(rect, Paint()..color = images.theme.desk)
      ..translate(rect.left, rect.top)
      ..scale(rect.width / scroll.width, rect.height / scroll.height);
    PdfPagesPainter(reading).paint(canvas, Size(scroll.width, scroll.height));
    canvas.restore();
    return true;
  }

  void _paintColumn(Canvas canvas, int id, Rect rect, Size viewport, double ratio) {
    final visible = rect.intersect(Offset.zero & viewport);
    if (visible.isEmpty || _disposed) return;
    canvas.drawRect(visible, Paint()..color = images.theme.desk);
    if (!_windows.containsKey(id) && engine.pdfEmbed(id) == null) return;
    final reading = _windows[id] ??= _start(id);
    reading.showColumn(rect, visible, ratio);
    if (reading.scroll == null) return;
    canvas
      ..save()
      ..translate(visible.left, visible.top);
    PdfPagesPainter(reading).paint(canvas, visible.size);
    canvas.restore();
  }

  void follow(List<FloatingEmbedOut> embeds, {Set<int> columns = const {}, Set<int> pinned = const {}}) {
    _pinned = pinned;
    for (final id in _used.toList()) {
      if (pinned.contains(id)) continue;
      final reading = _windows[id];
      if (reading == null || columns.contains(id) || embeds.any((e) => e.id == id) || engine.pdfEmbed(id) == null ||
          !(_hasPick(reading) || reading.panelOpen || reading.finder != null || speaker?.speaksIn(reading) == true)) {
        _rest(id);
      }
    }
    _built.removeWhere((id, _) => !_windows.containsKey(id));
    if (_windows.isEmpty) return;
    final open = {...columns, ...pinned, for (final e in embeds) if (e.pdf && e.state == FloatingState.open) e.id, ..._used};
    final gone = <int>[];
    for (final MapEntry(key: id, value: reading) in _windows.entries) {
      if (pinned.contains(id) && reading.column ||
          !open.contains(id) && !(tracksColumn(id) && engine.pdfEmbed(id)?.fullLength == true)) {
        gone.add(id);
      } else {
        if (!pinned.contains(id)) reading.overflow = false;
        reading.setParked(_used.contains(id) && !pinned.contains(id));
      }
    }
    if (gone.isEmpty) return;
    final readings = [for (final id in gone) _windows.remove(id)!];
    if (readings.contains(_picked)) _picked = null;
    for (final reading in readings) {
      _clearSelection(reading);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => readings.forEach(_finish));
  }

  void _finish(PdfReading reading) {
    _clearSelection(reading);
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

  Stream<(Rect, ui.Image)> exportPictures(int id, Rect rect, Rect frame, double density, bool column) async* {
    final embed = engine.pdfEmbed(id);
    if (embed == null) return;
    final marks = engine.pdfMarks(id);
    final pdf = _shelf.take(_pathOf(embed));
    double scale(Rect area) => math.min(density, 4096 / area.longestSide);
    try {
      await pdf.ready;
      final contents = pdf.contents;
      if (contents == null) return;
      final layout = pdfLayoutOf(_partsOf(embed), contents.sizes);
      if (!column) {
        final scroll = PdfScroll(layout, readingOf(id)?.place ?? _placeOf(embed), width: rect.width, height: rect.height);
        yield (rect, await _draw(pdf, layout, scroll.visible, rect.size, scale(rect), marks));
        return;
      }
      final visible = rect.intersect(frame);
      if (visible.isEmpty || layout.pages.isEmpty) return;
      final first = layout.indexAt((visible.top - rect.top) / rect.width);
      for (var i = first; i < layout.pages.length; i++) {
        final top = rect.top + layout.slotTop(i) * rect.width;
        if (top >= visible.bottom) break;
        final bottom = i + 1 == layout.pages.length ? rect.bottom : rect.top + layout.slotTop(i + 1) * rect.width;
        final area = Rect.fromLTRB(visible.left, math.max(top, visible.top), visible.right, math.min(bottom, visible.bottom));
        if (area.isEmpty) continue;
        final spot = (
          index: i,
          left: rect.left + PdfLayout.gap * rect.width - area.left,
          top: rect.top + layout.pageTop(i) * rect.width - area.top,
          width: PdfLayout.pageWidth * rect.width,
          height: layout.pageHeight(i) * rect.width,
        );
        yield (area, await _draw(pdf, layout, [spot], area.size, scale(area), marks));
      }
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  Future<ui.Image?> _picture(int id, int side) async {
    final embed = engine.pdfEmbed(id);
    if (embed == null) return null;
    _looks[id] = _lookOf(id)!;
    final marks = engine.pdfMarks(id);
    final pdf = _shelf.take(_pathOf(embed));
    try {
      await pdf.ready;
      final contents = pdf.contents;
      if (contents == null) return null;
      final reading = readingOf(id);
      final place = reading == null || reading.column ? _placeOf(embed) : reading.place;
      final scroll = PdfScroll(pdfLayoutOf(_partsOf(embed), contents.sizes), place, width: embed.width, height: embed.height);
      await pdf.wantMarks([for (final spot in scroll.visible) scroll.layout.pages[spot.index]]);
      return await _draw(pdf, scroll.layout, scroll.visible, Size(embed.width, embed.height),
          side / math.max(embed.width, embed.height), marks, transparent: true);
    } finally {
      _shelf.giveBack(pdf);
    }
  }

  Future<ui.Image> _draw(OpenPdf pdf, PdfLayout layout, List<PdfSpot> spots, Size size, double scale, List<PdfChange> marks,
      {bool transparent = false}) async {
    final recorder = ui.PictureRecorder();
    final area = Rect.fromLTWH(0, 0, size.width * scale, size.height * scale);
    final width = math.max(1, area.width.round());
    final height = math.max(1, area.height.round());
    final canvas = Canvas(recorder);
    if (!transparent) canvas.drawRect(area, Paint()..color = BrandTokens.light.desk);
    final drawn = <ui.Image>[];
    for (final spot in spots) {
      final page = layout.pages[spot.index];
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
    _clearSelection();
    images.drawPdf = null;
    images.paintPdfOverflow = null;
    images.paintColumn = null;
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
    final remove = [for (final change in changes.whereType<RemovePdfMark>()) int.parse(change.mark.id)];
    final add = changes.whereType<AddPdfMark>().toList();
    if (remove.length == 1 && add.length == 1 && add.single.mark.id == remove.single.toString()) {
      final later = canvasMarks().skip(remove.single + 1).toList();
      remove.addAll(later.map((change) => int.parse(change.mark.id)));
      add.addAll(later.cast<AddPdfMark>());
    }
    final changed = _windows.controller.changePdfMarks(_id, remove: remove, add: add);
    if (changed) {
      _windows
        ..redrawLater(_id)
        ..frames.changed(FrameReason.pdfPage);
    }
    return changed;
  }

  @override
  void recordPdfChanges(List<PdfChange> changes) => _windows._record(_path, changes);

  @override
  bool get marksStay => _windows.engine.pdfEmbed(_id)?.marksStay ?? false;
}
