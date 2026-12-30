import 'dart:async';

import 'package:flutter/foundation.dart';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_text.dart';
import '../canvas/render/picture_memory.dart';
import '../canvas/render/vello_scheduler.dart';
import '../pdf_links.dart';
import 'pdf_rasters.dart';

enum PdfTrouble { missing, locked, damaged }

class PdfShelf {
  PdfShelf(this.work, {required this.saveFailed, required this.opened, this.links, PictureMemory? memory})
      : memory = memory ?? PictureMemory();

  final PictureMemory memory;
  final PdfLinks? links;

  final WorkOrder work;

  final void Function(OpenPdf pdf, Object error) saveFailed;
  final void Function(OpenPdf pdf) opened;

  final _open = <String, OpenPdf>{};
  final _passwords = <String, String>{};
  final _versions = <String, PdfStamp>{};

  void acceptVersion(String path, PdfStamp? version) {
    if (version == null) {
      _versions.remove(path);
    } else {
      _versions[path] = version;
    }
  }

  void clearVersions() => _versions.clear();

  OpenPdf take(String path) => (_open[path] ??= OpenPdf._(path, this))
    .._users += 1
    .._idle?.cancel();

  void giveBack(OpenPdf pdf) {
    pdf._users -= 1;
    if (pdf._users > 0 || pdf._disposed) return;
    pdf._idle = Timer(const Duration(seconds: 2), () => _closeIfIdle(pdf));
  }

  void _closeIfIdle(OpenPdf pdf) {
    if (pdf._users != 0 || pdf._disposed || pdf._idle?.isActive == true) return;
    if (pdf._saving == null && pdf._unsaved.isEmpty) _close(pdf);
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

  final _writing = <OpenPdf>{};
  Set<OpenPdf> get _active => {..._open.values, ..._writing};

  Future<void> save() => Future.wait([for (final pdf in _active) pdf.save()]);

  bool get unsaved => _writing.isNotEmpty || _open.values.any((pdf) => pdf._unsaved.isNotEmpty);

  void askAgain() {
    for (final pdf in _open.values) {
      pdf.askedToSave = false;
    }
  }

  void retire(void Function(String, List<PdfChange>) keep) {
    for (final pdf in _active) {
      if (pdf.retired) continue;
      pdf._retired = keep;
      if (pdf._saving == null) keep(pdf.path, pdf.takeUnsaved());
    }
    clear();
  }

  void clear() {
    _passwords.clear();
    _open.values.toList().forEach(_close);
  }

  void dispose() {
    _saves.close();
    clear();
  }
}

class OpenPdf extends ChangeNotifier {
  OpenPdf._(this.path, this._shelf) {
    ready = _read();
  }

  static const savePause = Duration(seconds: 1);

  final String path;
  final PdfShelf _shelf;
  final _owner = Object();
  bool askedToSave = false;
  bool wrongPassword = false;
  late Future<void> ready;

  int _users = 0;
  Timer? _idle;
  bool _disposed = false;
  bool get closed => _disposed;

  PdfContents? contents;
  late PdfStamp _stamp;
  PdfStamp get stamp => _stamp;

  bool get _replaced => _shelf._versions[path] != _stamp;
  PdfTrouble? trouble;
  PdfRasters? rasters;

  Future<void> _read({String? typed}) async {
    trouble = null;
    try {
      if (PdfLinks.blocked(path)) throw const PdfMissing();
      final password = typed ?? _shelf._passwords[path];
      final read = await openPdf(path, owner: _owner, password: password, portable: _shelf.links?.isPortable(path) ?? false);
      if (_disposed) return;
      _shelf.remember(path, password);
      if (read.book.pageCount < 1) throw const FormatException('no pages');
      _stamp = read.stamp;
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
    _shelf._versions.putIfAbsent(path, () => _stamp);
    if (_replaced) {
      _unsaved.addAll(changes);
      _shelf.saveFailed(this, PdfSaveFailed.changed(_stamp));
      return;
    }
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

  Future<void>? _saving;
  void Function(String, List<PdfChange>)? _retired;
  bool get retired => _retired != null;

  Future<void> save() {
    _pause?.cancel();
    if (_saving case final pending?) return pending;
    if (retired || _unsaved.isEmpty) return Future.value();
    if (_replaced) {
      _shelf.saveFailed(this, PdfSaveFailed.changed(_stamp));
      return Future.value();
    }
    _shelf._writing.add(this);
    return _saving = _drain().whenComplete(() {
      _shelf._writing.remove(this);
      _saving = null;
      _retired?.call(path, takeUnsaved());
      _shelf._closeIfIdle(this);
    });
  }

  void _updateStamp(PdfStamp stamp) {
    if (!_replaced) _shelf._versions[path] = stamp;
    _stamp = stamp;
  }

  Future<void> _drain() async {
    while (!retired && _unsaved.isNotEmpty) {
      final changes = takeUnsaved();
      if (changes.isEmpty) return;
      try {
        _updateStamp(await savePdf(path, changes, owner: _owner));
        askedToSave = false;
      } catch (error, stack) {
        logFailure('Saving marks into a PDF failed', error, stack);
        if (error is PdfSaveFailed && error.restored != null) _updateStamp(error.restored!);
        _unsaved.insertAll(0, changes);
        if (!retired) _shelf.saveFailed(this, error);
        return;
      }
    }
  }

  Future<PdfPageText> text(int page) => readPdfText(path, page);

  @override
  void dispose() {
    final saving = save();
    _disposed = true;
    _idle?.cancel();
    rasters?.dispose();
    Future<void> close() => closePdf(path, owner: _owner);
    unawaited(path.startsWith('content://') && _saving != null ? saving.whenComplete(close) : close());
    super.dispose();
  }
}
