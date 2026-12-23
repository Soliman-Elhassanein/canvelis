import 'dart:async';
import 'dart:developer' show log;
import 'dart:io';

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/pdf_pages.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../theme/brand.dart';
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
          backgroundColor: BrandTokens.of(context).surface,
          surfaceTintColor: Colors.transparent,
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
      await _settle(pdf, error is PdfSaveFailed ? error.problem : PdfSaveProblem.cannotWrite);
    } finally {
      _asking -= 1;
    }
  }

  Future<void> _settle(OpenPdf pdf, PdfSaveProblem problem) async {
    final path = pdf.path;
    final name = File(path).uri.pathSegments.last;
    switch (problem) {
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
        if (!alive()) return;
        final unsaved = pdf.takeUnsaved();
        add ? windows().restart(path, keep: unsaved) : windows().drop(path, unsaved);
      case PdfSaveProblem.cannotAppend:
        final stay = await _ask(
          title: "Canvelis can't mark this PDF",
          body: "“$name” is built in a way that Canvelis can't add to safely, so the file was left as it is. "
              'Your marks can stay in this canvas instead.',
          no: 'Drop my marks',
          yes: 'Keep them in the canvas',
        );
        if (!alive()) return;
        final unsaved = pdf.takeUnsaved();
        stay ? windows().keepInCanvas(path, unsaved) : windows().drop(path, unsaved);
      case PdfSaveProblem.cannotWrite:
        final mine = path.startsWith('${folder()}/');
        final yes = await _ask(
          title: "Your marks aren't saved yet",
          body: "Canvelis can't write to “$name”. The file may be read-only, or the disk may be full."
              "${mine ? '' : ' Canvelis can make a copy in your Canvelis folder and save your marks there.'}",
          no: 'Not now',
          yes: mine ? 'Try again' : 'Make a copy',
        );
        if (!alive()) return;
        if (yes && mine) return windows().restart(path, keep: pdf.takeUnsaved());
        final copied = yes ? await engine.copyPdf(path, folder: folder()!) : null;
        if (!alive()) return;
        if (copied?.fileName case final link?) {
          return windows().relink(path, link: link, original: false, keep: pdf.takeUnsaved());
        }
        if (copied?.problem case final problem?) toast(copyProblemText(problem));
        if (pdf.closed) windows().keepForLater(path, pdf.takeUnsaved());
    }
  }

  Future<void> find(int id, String missing) async {
    if (_finding) return;
    _finding = true;
    try {
      await _find(id, missing);
    } catch (error, stack) {
      log('Finding a PDF failed', error: error, stackTrace: stack);
      if (alive()) toast("Canvelis couldn't open that PDF. It may be damaged.");
    } finally {
      _finding = false;
    }
  }

  Future<void> _find(int id, String missing) async {
    final picked = await pickPdf();
    final embed = engine.pdfEmbed(id);
    if (picked == null || !alive() || embed == null) return;
    final (:path, :mayEdit) = picked;
    final read = await readPdfAskingPassword(context, alive, path);
    if (read == null || !alive()) return;
    if (read.book.pageCount < windows().pagesNeededAt(missing)) {
      return toast("That PDF doesn't have all the pages this canvas shows.");
    }
    windows().remember(path, read.password);
    if (embed.original && mayEdit) return windows().relink(missing, link: path, original: true);
    final home = '${folder()}/';
    if (path.startsWith(home)) {
      return windows().relink(missing, link: path.substring(home.length), original: false);
    }
    final copied = await engine.copyPdf(path, folder: folder()!);
    if (!alive()) return;
    if (copied.fileName case final link?) {
      windows().remember('${folder()}/$link', read.password);
      windows().relink(missing, link: link, original: false);
    } else {
      toast(copyProblemText(copied.problem!));
    }
  }
}
