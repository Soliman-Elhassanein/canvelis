import 'dart:async';

import 'package:flutter/foundation.dart';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_text.dart';
import '../canvas/render/picture_memory.dart';
import '../canvas/render/vello_scheduler.dart';
import 'pdf_rasters.dart';

enum PdfTrouble { missing, locked, damaged }

class PdfShelf {
  PdfShelf(this.work, {required this.saveFailed, required this.opened, PictureMemory? memory})
      : memory = memory ?? PictureMemory();

  final PictureMemory memory;

  final WorkOrder work;

  final void Function(OpenPdf pdf, Object error) saveFailed;
  final void Function(OpenPdf pdf) opened;

  final _open = <String, OpenPdf>{};
  final _passwords = <String, String>{};

  OpenPdf take(String path) => (_open[path] ??= OpenPdf._(path, this))
    .._users += 1
    .._idle?.cancel();

  void giveBack(OpenPdf pdf) {
    pdf._users -= 1;
    if (pdf._users > 0 || pdf._disposed) return;
    pdf._idle = Timer(const Duration(seconds: 2), () => _close(pdf));
  }

  void forget(String path) {
    if (_open[path] case final pdf?) _close(pdf);
  }

  void remember(String path, String? password) {
    if (password != null) _passwords[path] = password;
  }

  void moved(String from, String to) => remember(to, _passwords[from]);

  void _close(OpenPdf pdf) {
    if (_open[pdf.path] == pdf) _open.remove(pdf.path);
    pdf.dispose();
  }

  final _unsaved = <OpenPdf>{};
  late final _saves = VelloScheduler<OpenPdf>(work, (pdf) async {
    while (_unsaved.remove(pdf)) {
      await pdf.save();
    }
  }, maxActive: 1);

  void _saveLater(OpenPdf pdf) => _saves.want(const [], save: _unsaved..add(pdf));

  Future<void> save() => Future.wait([for (final pdf in _open.values) pdf.save()]);

  bool get unsaved => _open.values.any((pdf) => pdf._unsaved.isNotEmpty);

  void askAgain() {
    for (final pdf in _open.values) {
      pdf.askedToSave = false;
    }
  }

  void dispose() {
    _saves.close();
    _open.values.toList().forEach(_close);
  }
}

class OpenPdf extends ChangeNotifier {
  OpenPdf._(this.path, this._shelf) {
    ready = _read();
  }

  static const savePause = Duration(seconds: 1);

  final String path;
  final PdfShelf _shelf;
  bool askedToSave = false;
  bool wrongPassword = false;
  late Future<void> ready;

  int _users = 0;
  Timer? _idle;
  bool _disposed = false;
  bool get closed => _disposed;

  PdfContents? contents;
  PdfTrouble? trouble;
  PdfRasters? rasters;

  Future<void> _read({String? typed}) async {
    trouble = null;
    try {
      final password = typed ?? _shelf._passwords[path];
      final read = await openPdf(path, password: password);
      _shelf.remember(path, password);
      if (_disposed) return;
      if (read.book.pageCount < 1) throw const FormatException('no pages');
      contents = read;
      rasters = PdfRasters((area, {wanted}) => renderPdf(path, area, wanted: wanted, overlayNotes: true), read.sizes, _shelf.work,
          memory: _shelf.memory)..addListener(_drawn);
    } on PdfNeedsPassword {
      trouble = PdfTrouble.locked;
      wrongPassword = typed != null;
    } on PdfMissing {
      trouble = PdfTrouble.missing;
    } catch (error, stack) {
      logFailure('Opening a PDF failed', error, stack);
      trouble = PdfTrouble.damaged;
    }
    if (_disposed) return;
    notifyListeners();
    if (contents != null) _shelf.opened(this);
  }

  void unlock(String password) {
    if (trouble == PdfTrouble.locked) ready = _read(typed: password);
  }

  final links = <int, List<PdfLink>>{};
  final marks = <int, List<PdfMark>>{};
  final _asked = <int>{};
  final _undrawn = <({int page, PdfMark mark}), int?>{};
  Iterable<({int page, PdfMark mark})> get undrawn => _undrawn.keys;

  Iterable<({int page, PdfMark mark})> get pendingOverlays =>
      _undrawn.keys.where((fresh) => fresh.mark is PdfNoteMark || _undrawn[fresh] == null);

  Iterable<PdfMark> missingFrom(int page, int version) sync* {
    for (final entry in _undrawn.entries) {
      final fresh = entry.key;
      if (fresh.page != page || fresh.mark is PdfNoteMark) continue;
      if (entry.value case final applied? when applied > version) yield fresh.mark;
    }
  }

  Future<void> wantLinks(List<int> pages) async {
    final missing = [for (final page in pages) if (!links.containsKey(page)) page];
    if (missing.isEmpty) return;
    for (final page in missing) {
      links[page] = const [];
    }
    try {
      final targets = await readPdfLinks(path, missing, wanted: () => !_disposed);
      if (_disposed) return;
      for (final (i, page) in missing.indexed) {
        links[page] = targets[i];
      }
      if (targets.any((links) => links.isNotEmpty)) notifyListeners();
    } on PdfJobDropped {
      return;
    } catch (error, stack) {
      logFailure('Reading the links of a PDF failed', error, stack);
    }
  }

  Future<void> wantMarks(List<int> pages, {bool patient = false}) async {
    final missing = [for (final page in pages) if (_asked.add(page)) page];
    if (missing.isEmpty) return;
    try {
      final read = await readPdfMarks(path, missing, patient: patient, wanted: () => !_disposed);
      if (_disposed) return;
      for (final (i, page) in missing.indexed) {
        marks[page] = read[i];
      }
      notifyListeners();
    } on PdfJobDropped {
      return;
    } catch (error, stack) {
      logFailure('Reading the marks of a PDF failed', error, stack);
    }
  }

  void change(List<PdfChange> changes) {
    for (final PdfChange(:page, :mark) in changes) {
      _undrawn.removeWhere((fresh, _) => fresh.mark.key == mark.key);
      marks[page]?.removeWhere((other) => other.key == mark.key ||
          other.origin != null && mark.origin?.group.contains(other.origin!.group.first) == true);
    }
    for (final change in changes.whereType<AddPdfMark>()) {
      marks[change.page]?.add(change.mark);
      if (change.mark.origin == null) _undrawn[(page: change.page, mark: change.mark)] = null;
    }
    _unsaved.addAll(changes);
    _pause?.cancel();
    _pause = Timer(savePause, () => _shelf._saveLater(this));
    unawaited(_apply(changes, unread: [for (final change in changes) if (marks[change.page] == null || change.mark.origin != null) change.page]));
    notifyListeners();
  }

  Future<void> _apply(List<PdfChange> changes, {required List<int> unread}) async {
    final applied = changePdf(path, changes);
    final versions = rasters?.redrawPages({for (final change in changes) change.page});
    try {
      await applied;
    } catch (error, stack) {
      logFailure('Marking a PDF failed', error, stack);
    }
    if (_disposed) return;
    _asked.removeAll(unread);
    unawaited(wantMarks(unread));
    for (final fresh in _undrawn.keys.toList()) {
      if (changes.any((change) => identical(change.mark, fresh.mark))) {
        _undrawn[fresh] = versions?[fresh.page];
      }
    }
    _drawn();
  }

  void _drawn() {
    final before = _undrawn.length;
    _undrawn.removeWhere((fresh, version) => version != null && rasters!.upToDate(fresh.page) &&
        !rasters!.hasOlderImage(fresh.page, version));
    if (_undrawn.length != before) notifyListeners();
  }

  final _unsaved = <PdfChange>[];
  Timer? _pause;

  List<PdfChange> takeUnsaved() {
    final changes = netChanges(_unsaved);
    _unsaved.clear();
    return changes;
  }

  Future<void> save() async {
    _pause?.cancel();
    final changes = takeUnsaved();
    if (changes.isEmpty) return;
    try {
      await savePdf(path, changes);
      askedToSave = false;
    } catch (error, stack) {
      logFailure('Saving marks into a PDF failed', error, stack);
      _unsaved.insertAll(0, changes);
      _shelf.saveFailed(this, error);
    }
  }

  Future<PdfPageText> text(int page) => readPdfText(path, page);

  @override
  void dispose() {
    unawaited(save());
    _disposed = true;
    _idle?.cancel();
    rasters?.dispose();
    unawaited(path.startsWith('content://') ? ready.then((_) => closePdf(path)) : closePdf(path));
    super.dispose();
  }
}
