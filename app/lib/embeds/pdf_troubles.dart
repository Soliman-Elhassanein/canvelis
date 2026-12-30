import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/pdf_pages.dart';
import '../library_paths.dart';
import '../pdf_links.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show PdfCopyProblem;
import 'open_pdf.dart';
import 'pdf_import.dart';
import 'pdf_password.dart';
import 'pdf_windows.dart';

class PdfTroubles {
  PdfTroubles({required this.engine, required this.windows, required this.context, required this.alive, required this.toast,
      required this.folder});

  final RustEngine engine;
  final PdfWindows Function() windows;
  final BuildContext Function() context;
  final bool Function() alive;
  final ShowCanvasToast toast;
  final String? Function() folder;

  bool _finding = false;

  Future<bool> _ask({required String title, required String body, required String no, required String yes}) async =>
      await showDialog<bool>(
        context: context(),
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 400), child: Text(body)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
              child: Text(no),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              style: FilledButton.styleFrom(minimumSize: const Size(80, 48)),
              child: Text(yes),
            ),
          ],
        ),
      ) ??
      false;

  int _asking = 0;

  bool get asking => _asking > 0;

  Future<void> saveFailed(OpenPdf pdf, Object error) async {
    if (!alive() || pdf.askedToSave) return;
    pdf.askedToSave = true;
    _asking += 1;
    try {
      await _settle(pdf, error is PdfSaveFailed ? error : const PdfSaveFailed(PdfSaveProblem.cannotWrite));
    } finally {
      _asking -= 1;
    }
  }

  Future<void> _settle(OpenPdf pdf, PdfSaveFailed failure) async {
    final path = pdf.path;
    final name = File(path).uri.pathSegments.last;
    switch (failure.problem) {
      case PdfSaveProblem.cannotOpen:
        toast("Canvelis can't find “$name” any more. Your last marks wait until you find the file.");
        windows().restart(path, keep: pdf.takeUnsaved());
      case PdfSaveProblem.markRefused:
        toast("Canvelis couldn't save your last changes in “$name”, so it took them back.");
        windows().drop(path, pdf.takeUnsaved());
      case PdfSaveProblem.changedElsewhere:
        final add = await _ask(
          title: 'This PDF has changed',
          body: 'Another app changed “$name” while it was open here. '
              'Canvelis can add your new marks to the changed file, or drop them and leave the file as it is.',
          no: 'Drop my marks',
          yes: 'Add my marks',
        );
        if (!alive() || pdf.retired) return;
        if (add && failure.replacement == null) return;
        windows().resolveReplacement(path, approved: add ? failure.replacement : null, changes: pdf.takeUnsaved());
      case PdfSaveProblem.cannotAppend:
        final stay = await _ask(
          title: "Canvelis can't mark this PDF",
          body: "“$name” is built in a way that Canvelis can't add to safely, so the file was left as it is. "
              'Your marks can stay in this canvas instead.',
          no: 'Drop my marks',
          yes: 'Keep them in the canvas',
        );
        if (!alive() || pdf.retired) return;
        final unsaved = pdf.takeUnsaved();
        stay ? windows().keepInCanvas(path, unsaved) : windows().drop(path, unsaved);
      case PdfSaveProblem.cannotWrite:
        final home = folder();
        final revision = windows().links.revision;
        final expected = pdf.stamp;
        final retry = home == null || path.startsWith('$home/');
        final yes = await _ask(
          title: "Your marks aren't saved yet",
          body: "Canvelis can't write to “$name”. The file may be read-only, or the disk may be full."
              "${retry ? '' : ' Canvelis can make a copy in your Canvelis folder and save your marks there.'}",
          no: 'Not now',
          yes: retry ? 'Try again' : 'Make a copy',
        );
        if (!alive() || pdf.retired) return;
        if (yes && retry) return windows().restart(path, keep: pdf.takeUnsaved());
        if (yes && home != null) {
          try {
            await _recoverCopy(pdf, home, revision, expected);
            return;
          } on PdfCopyProblem catch (problem) {
            if (alive() && !pdf.retired) toast(copyProblemText(problem));
          } catch (error, stack) {
            logFailure('Recovering pending PDF marks failed', error, stack);
            if (alive() && !pdf.retired) toast(copyProblemText(PdfCopyProblem.cannotRead));
          }
        }
        if (!alive() || pdf.retired) return;
        if (pdf.closed) windows().keepForLater(path, pdf.takeUnsaved());
    }
  }

  Future<void> _recoverCopy(OpenPdf pdf, String home, int revision, PdfStamp expected) async {
    final path = pdf.path;
    final name = LibraryPaths.basename(path);
    bool current() => alive() && !pdf.retired && windows().links.revision == revision && folder() == home &&
        windows().hasSource(path) && PdfLinks.regularFile(path);
    if (!current()) throw const PdfMissing();
    final before = File(path).statSync();
    bool readable() {
      if (!current()) return false;
      final stat = File(path).statSync();
      return stat.modified == expected.modified && stat.size == expected.length && stat.changed == before.changed &&
          (Platform.isWindows || (stat.mode & 0x124) != 0);
    }

    if (!readable()) throw const PdfMissing();
    if (!LibraryPaths.isSafeSegment(name)) throw const PdfMissing();
    final temp = Directory(Directory.systemTemp.resolveSymbolicLinksSync()).createTempSync('canvelis-pdf-');
    final snapshot = File(LibraryPaths.context.join(temp.path, name));
    FileStat? captured;
    try {
      await snapshotPdf(path, snapshot.path, expected, wanted: readable);
      captured = snapshot.statSync();
      if (!readable()) throw const PdfMissing();
      final directory = Directory(home);
      if (FileSystemEntity.typeSync(home, followLinks: false) == FileSystemEntityType.notFound) {
        if (!LibraryPaths.equals(directory.parent.path, directory.parent.resolveSymbolicLinksSync())) {
          throw PdfCopyProblem.cannotWrite;
        }
        directory.createSync();
      }
      if (!LibraryPaths.equals(home, directory.resolveSymbolicLinksSync())) throw PdfCopyProblem.cannotWrite;
      final ending = ' ${expected.digest.substring(0, 8)}.pdf';
      final matches = directory.listSync(followLinks: false).where((entry) => entry.path.endsWith(ending)).toList();
      if (matches.any((entry) => entry is! File)) throw PdfCopyProblem.cannotWrite;
      matches.sort((a, b) => a.path.compareTo(b.path));
      for (final entry in matches) {
        final link = LibraryPaths.basename(entry.path);
        if (!PdfLinks.isCopyName(link)) continue;
        final stat = entry.statSync();
        if (stat.size != expected.length || stat.mode & 0x92 == 0) continue;
        final stamp = await recoveryStamp(entry.path);
        if (!readable()) throw const PdfMissing();
        if (!_unchanged(File(entry.path), stat)) throw PdfCopyProblem.cannotWrite;
        if (stamp == null || stamp.digest != expected.digest || stamp.length != expected.length) continue;
        windows().relink(path, link: link, original: false, copyStamp: stamp, pending: pdf);
        return;
      }
      final stage = directory.createTempSync('.canvelis-');
      try {
        final copied = await engine.copyPdf(snapshot.path, folder: stage.path);
        final name = copied.fileName;
        if (name == null || !PdfLinks.isCopyName(name)) throw copied.problem ?? PdfCopyProblem.cannotWrite;
        final staged = File('${stage.path}/$name');
        final stat = staged.statSync();
        var owned = stat.size == expected.length;
        try {
          if (!readable()) throw const PdfMissing();
          final stamp = await recoveryStamp(staged.path);
          if (stamp == null) throw PdfCopyProblem.cannotWrite;
          owned = stamp.digest == expected.digest && stamp.length == expected.length;
          if (!readable()) throw const PdfMissing();
          if (!owned || stat.mode & 0x92 == 0 || !_unchanged(staged, stat)) throw PdfCopyProblem.cannotWrite;
          final link = _separateCopy(staged, directory, name, numbered: matches.isNotEmpty);
          owned = false;
          windows().relink(path, link: link, original: false, copyStamp: stamp, pending: pdf);
        } finally {
          if (owned && _unchanged(staged, stat)) staged.deleteSync();
        }
      } finally {
        if (stage.listSync(followLinks: false).isEmpty) stage.deleteSync();
      }
    } finally {
      if (snapshot.existsSync() && (captured == null || _unchanged(snapshot, captured))) snapshot.deleteSync();
      if (temp.listSync(followLinks: false).isEmpty) temp.deleteSync();
    }
  }

  bool _unchanged(File file, FileStat before) {
    if (!PdfLinks.regularFile(file.path)) return false;
    final stat = file.statSync();
    return stat.size == before.size && stat.modified == before.modified && stat.changed == before.changed && stat.mode == before.mode;
  }

  String _separateCopy(File staged, Directory directory, String name, {required bool numbered}) {
    final stem = LibraryPaths.context.basenameWithoutExtension(name);
    for (var number = numbered ? 2 : 1; ; number++) {
      final link = number == 1 ? name : '$stem $number.pdf';
      final target = '${directory.path}/$link';
      if (FileSystemEntity.typeSync(target, followLinks: false) != FileSystemEntityType.notFound) continue;
      if (publishPdfCopy(staged.path, target)) return link;
      if (FileSystemEntity.typeSync(target, followLinks: false) == FileSystemEntityType.notFound) throw PdfCopyProblem.cannotWrite;
    }
  }

  Future<void> find(int id, String missing) async {
    if (_finding) return;
    _finding = true;
    try {
      await _find(id, missing);
    } catch (error, stack) {
      logFailure('Finding a PDF failed', error, stack);
      if (alive()) toast("Canvelis couldn't open that PDF. It may be damaged.");
    } finally {
      _finding = false;
    }
  }

  Future<void> _find(int id, String missing) async {
    final revision = windows().links.revision;
    bool current() => alive() && windows().links.revision == revision;
    if (folder() == null && engine.pdfEmbed(id)?.original == false) return toast('Choose a canvas folder first.');
    final picked = await pickPdf();
    final embed = engine.pdfEmbed(id);
    if (picked == null || !current() || embed == null) return;
    final (:path, :original) = picked;
    final read = await readPdfAskingPassword(context, current, path);
    if (read == null || !current()) return;
    if (read.book.pageCount < windows().pagesNeededAt(missing)) {
      return toast("That PDF doesn't have all the pages this canvas shows.");
    }
    if (embed.original && original != null) {
      windows().remember(original, read.password);
      return windows().relink(missing, link: original, original: true);
    }
    final destination = folder();
    if (destination == null) return toast('Choose a canvas folder first.');
    windows().remember(path, read.password);
    final home = '$destination/';
    if (path.startsWith(home)) {
      return windows().relink(missing, link: path.substring(home.length), original: false);
    }
    final copied = await engine.copyPdf(path, folder: destination);
    if (!current()) return;
    if (copied.fileName case final link?) {
      windows().remember('$destination/$link', read.password);
      windows().relink(missing, link: link, original: false);
    } else {
      toast(copyProblemText(copied.problem!));
    }
  }
}
