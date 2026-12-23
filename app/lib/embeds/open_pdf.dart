import 'dart:async';
import 'dart:developer' show log;

import 'package:flutter/foundation.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_text.dart';
import 'pdf_rasters.dart';

enum PdfTrouble { missing, locked, damaged }

class PdfShelf {
  PdfShelf({required this.saveFailed});

  final void Function(OpenPdf pdf, Object error) saveFailed;

  final _open = <String, OpenPdf>{};

  OpenPdf take(String path) => (_open[path] ??= OpenPdf._(path, saveFailed))
    .._users += 1
    .._idle?.cancel();

  void giveBack(OpenPdf pdf) {
    pdf._users -= 1;
    if (pdf._users > 0) return;
    pdf._idle = Timer(const Duration(seconds: 2), () => _close(pdf));
  }

  void _close(OpenPdf pdf) {
    if (_open[pdf.path] == pdf) _open.remove(pdf.path);
    pdf.dispose();
  }

  Future<void> save() => Future.wait([for (final pdf in _open.values) pdf.save()]);

  void dispose() => _open.values.toList().forEach(_close);
}

class OpenPdf extends ChangeNotifier {
  OpenPdf._(this.path, this._saveFailed) {
    ready = _read();
  }

  static const savePause = Duration(seconds: 1);

  final String path;
  final void Function(OpenPdf pdf, Object error) _saveFailed;
  late final Future<void> ready;

  int _users = 0;
  Timer? _idle;
  bool _disposed = false;

  PdfContents? contents;
  PdfTrouble? trouble;
  PdfRasters? rasters;

  Future<void> _read() async {
    try {
      final read = await openPdf(path);
      if (_disposed) return;
      if (read.book.pageCount < 1) throw const FormatException('no pages');
      contents = read;
      rasters = PdfRasters((area, {wanted}) => renderPdf(path, area, wanted: wanted), read.sizes)..addListener(_drawn);
    } on PdfNeedsPassword {
      trouble = PdfTrouble.locked;
    } on PdfMissing {
      trouble = PdfTrouble.missing;
    } catch (error, stack) {
      log('Opening a PDF failed', error: error, stackTrace: stack);
      trouble = PdfTrouble.damaged;
    }
    if (!_disposed) notifyListeners();
  }

  final marks = <int, List<PdfMark>>{};
  final _asked = <int>{};
  final _undrawn = <({int page, PdfMark mark}), bool>{};
  Iterable<({int page, PdfMark mark})> get undrawn => _undrawn.keys;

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
      log('Reading the marks of a PDF failed', error: error, stackTrace: stack);
    }
  }

  void change(List<PdfChange> changes) {
    for (final PdfChange(:page, :mark) in changes) {
      _undrawn.removeWhere((fresh, _) => fresh.mark.id == mark.id);
      marks[page]?.removeWhere((other) => other.id == mark.id);
    }
    for (final change in changes.whereType<AddPdfMark>()) {
      marks[change.page]?.add(change.mark);
      _undrawn[(page: change.page, mark: change.mark)] = false;
    }
    _unsaved.addAll(changes);
    _pause?.cancel();
    _pause = Timer(savePause, () => unawaited(save()));
    unawaited(_apply(changes, unread: [for (final change in changes) if (marks[change.page] == null) change.page]));
    notifyListeners();
  }

  Future<void> _apply(List<PdfChange> changes, {required List<int> unread}) async {
    try {
      await changePdf(path, changes);
    } catch (error, stack) {
      log('Marking a PDF failed', error: error, stackTrace: stack);
    }
    if (_disposed) return;
    _asked.removeAll(unread);
    unawaited(wantMarks(unread));
    for (final fresh in _undrawn.keys.toList()) {
      if (changes.any((change) => identical(change.mark, fresh.mark))) _undrawn[fresh] = true;
    }
    for (final page in {for (final change in changes) change.page}) {
      rasters?.redraw(page);
    }
    _drawn();
  }

  void _drawn() {
    final before = _undrawn.length;
    _undrawn.removeWhere((fresh, applied) => applied && rasters!.upToDate(fresh.page));
    if (_undrawn.length != before) notifyListeners();
  }

  final _unsaved = <PdfChange>[];
  Timer? _pause;

  Future<void> save() async {
    _pause?.cancel();
    final changes = netChanges(_unsaved);
    _unsaved.clear();
    if (changes.isEmpty) return;
    try {
      await savePdf(path, changes);
    } catch (error, stack) {
      log('Saving marks into a PDF failed', error: error, stackTrace: stack);
      _unsaved.insertAll(0, changes);
      _saveFailed(this, error);
    }
  }

  Future<PdfPageText> text(int page) => readPdfText(path, page);

  @override
  void dispose() {
    unawaited(save());
    _disposed = true;
    _idle?.cancel();
    rasters?.dispose();
    unawaited(closePdf(path));
    super.dispose();
  }
}
